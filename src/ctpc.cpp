#include <iostream>
#include <stdio.h>
#include <string>

// malloc.h does not exist on macOS; stdlib.h below declares malloc/free.
#ifndef __APPLE__
#include "malloc.h"
#endif
#include "string.h"
#include "stdlib.h"

#include "CustomMdSpi.h"
#include "CustomTradeSpi.h"

#include "assert.h"

#include <errno.h>
#include <unistd.h>
#include <sys/stat.h>

extern "C" {
#include "log.h"
#include "ctp_stdio.h"
#include "ctpc.h"
}

// CTP 6.7.13+ merges production and evaluation APIs into one binary, selected
// by the trailing bIsProductionMode argument. Older headers (6.7.10) do not
// take that argument; detect at compile time so both still build.
template <typename Api>
static auto create_md_api(const char * flow, bool production, int)
    -> decltype(Api::CreateFtdcMdApi(flow, false, false, production)) {
    return Api::CreateFtdcMdApi(flow, false, false, production);
}

template <typename Api>
static CThostFtdcMdApi * create_md_api(const char * flow, bool production, long) {
    if (!production)
        log_warn("ctp_md_start | evaluation mode requires CTP 6.7.13+; ignoring");
    return Api::CreateFtdcMdApi(flow);
}

template <typename Api>
static auto create_trader_api(const char * flow, bool production, int)
    -> decltype(Api::CreateFtdcTraderApi(flow, production)) {
    return Api::CreateFtdcTraderApi(flow, production);
}

template <typename Api>
static CThostFtdcTraderApi * create_trader_api(const char * flow, bool production, long) {
    if (!production)
        log_warn("ctp_trader_start | evaluation mode requires CTP 6.7.13+; ignoring");
    return Api::CreateFtdcTraderApi(flow);
}

extern "C" {

/*
 * CTP flow files (*.con) go to <base>/<root>/<broker>/<user>/.
 *
 * Linux: /dev/shm, a tmpfs, as the SDK expects.
 * macOS: there is no /dev/shm; $TMPDIR is a per-user directory under
 * /var/folders, which is both writable and private, unlike /tmp.
 * CTPC_FLOW_DIR overrides either.
 */
static const char * ctp_flow_base(void) {
    const char * env = getenv("CTPC_FLOW_DIR");
    if (env != NULL && env[0] == '/')
        return env;
#ifdef __APPLE__
    env = getenv("TMPDIR");
    if (env != NULL && env[0] == '/')
        return env;
    return "/tmp";
#else
    return "/dev/shm";
#endif
}


// mkdir one level, then make sure it is a real directory owned by us
static int ctp_flow_mkdir(const char * path) {
    struct stat st;
    if (mkdir(path, 0700) != 0 && errno != EEXIST) {
        log_error("flow path | mkdir %s | %s", path, strerror(errno));
        return -1;
    }
    if (lstat(path, &st) != 0) {
        log_error("flow path | lstat %s | %s", path, strerror(errno));
        return -1;
    }
    if (!S_ISDIR(st.st_mode) || st.st_uid != getuid()) {
        log_error("flow path | %s is not a directory owned by uid %d", path, (int)getuid());
        return -1;
    }
    return 0;
}

// build <base>/<root>/<broker>/<user>/ (with trailing '/') and create it
static int ctp_flow_path(char * out, size_t n, const char * root, const char * broker, const char * user) {
    const char * parts[3] = { root, broker, user };
    const char * base = ctp_flow_base();
    size_t len = (size_t)snprintf(out, n, "%s", base);

    // A base from the environment may end with '/'; do not double it.
    while (len > 1 && out[len - 1] == '/')
        out[--len] = '\0';

    for (int i = 0; i < 3; i++) {
        const char * p = (parts[i] && parts[i][0]) ? parts[i] : "_";
        if (strchr(p, '/') || strcmp(p, ".") == 0 || strcmp(p, "..") == 0) {
            log_error("flow path | invalid component: %s", p);
            return -1;
        }
        int r = snprintf(out + len, n - len, "/%s", p);
        if (r < 0 || (size_t)r >= n - len) {
            out[len] = '\0';
            log_error("flow path | too long: %s/%s", out, p);
            return -1;
        }
        len += (size_t)r;
        if (ctp_flow_mkdir(out) != 0)
            return -1;
    }

    if (len + 1 >= n) {
        log_error("flow path | too long: %s/", out);
        return -1;
    }
    out[len] = '/';
    out[len + 1] = '\0';
    return 0;
}

// RegisterFront crashes inside the SDK on an address without "protocol://"
// (e.g. "1.2.3.4:5" instead of "tcp://1.2.3.4:5"), so refuse those here.
static int ctp_front_addr_ok(const char * addr) {
    const char * p = strstr(addr, "://");
    if (p == NULL || p == addr || p[3] == '\0') {
        log_error("front address %s is not protocol://host:port, e.g. tcp://host:port", addr);
        return 0;
    }
    return 1;
}

// MD API
#define _api(md) ((CThostFtdcMdApi *)((md)->_api))
#define _spi(md) ((CustomMdSpi *)((md)->_spi))

int ctp_md_start(ctp_md_t * md) {
    if( (md->_api != NULL) || (md->_spi != NULL) ) { 
        log_debug("api/spi already initialized, abort ctp_md_start");
        return 0;
    }
    if (!ctp_front_addr_ok(md->front_addr))
        return 0;

    char flow[256];
    if (ctp_flow_path(flow, sizeof(flow), "ctp_md", md->broker, md->user) != 0) {
        log_error("ctp_md_start | flow path not ready, abort");
        return 0;
    }

    log_debug("ctp_md_start | init Spi/Api | flow path %s | mode %s",
        flow, md->production_mode ? "production" : "eval");

	ctp_stdio_init();
	CThostFtdcMdApi * pMdUserApi = create_md_api<CThostFtdcMdApi>(flow, md->production_mode, 0);   // 创建行情实例
	if (pMdUserApi == NULL) {
		log_error("ctp_md_start | CreateFtdcMdApi failed");
		return 0;
	}

	CustomMdSpi * pMdUserSpi = new CustomMdSpi();       // 创建行情回调实例
	// 我们需要保存这个member变量，这个变量在Login的过程中有用到
	pMdUserSpi->g_pMdUserApi = pMdUserApi;
	pMdUserSpi->_md = md;
	md->state = CTPC_MD_DISCONNECTED;
	pMdUserSpi->g_pMdUserApi->RegisterSpi(pMdUserSpi);               // 注册事件类
	pMdUserSpi->g_pMdUserApi->RegisterFront(md->front_addr);           // 设置行情前置地址
	
	md->_spi = (void *)pMdUserSpi;
	md->_api = (void *)(pMdUserSpi->g_pMdUserApi);

	_api(md)->Init();

    return 1;
}

int ctp_md_stop(ctp_md_t * md) {
    log_debug("ctp_md_stop");
    // Release API First
    if( _api(md) ) {
        _api(md)->RegisterSpi(NULL);
        _api(md)->Release();
        md->_api = NULL;
    }
    if( _spi(md) ) {
        // Delete Spi
        delete _spi(md);
        md->_spi = NULL;
    }

    // Release() has returned, so no callback can queue anything more; what is
    // left belongs to the session that just ended.
    int dropped = ctp_md_drain(md);
    if (dropped > 0)
        log_debug("ctp_md_stop | dropped %d pending messages", dropped);

    md->state = CTPC_MD_DISCONNECTED;

    return 1;
}


ctp_md_t * ctp_md_init(ctp_md_t * md, const char front_addr[], const char broker[], const char user[]) 
{
    log_debug("ctp_md_init | api version | %s", CThostFtdcMdApi::GetApiVersion());
    log_debug("ctp_md_init | %s | %s", front_addr, broker);

	// <TODO> Check string length
	strcpy(md->front_addr, &front_addr[0]);
	strcpy(md->broker, &broker[0]);
	strcpy(md->user, &user[0]);

    md->_api = NULL;
    md->_spi = NULL;

	md->state = CTPC_MD_DISCONNECTED;
	md->production_mode = true;

	return md;
}

int ctp_md_subscribe(ctp_md_t * md, char * symbols [], int num) {
    if (_api(md) == NULL)
        return CTPC_E_NOT_STARTED;
    return _api(md)->SubscribeMarketData(symbols, num);
}
int ctp_md_unsubscribe(ctp_md_t * md, char * symbols [], int num) {
    if (_api(md) == NULL)
        return CTPC_E_NOT_STARTED;
    return _api(md)->UnSubscribeMarketData(symbols, num);
}

// Trader API
#undef _spi
#undef _api
#define _spi(t) ((CustomTradeSpi *)((t)->_spi))
#define _api(t) ((CThostFtdcTraderApi *)((t)->_api))

ctp_trader_t * ctp_trader_init(
    ctp_trader_t * trader, 
    const char front_addr[], const char broker[], 
    const char user[], const char password[],
    const char app_id[], const char auth_code[]
    )
{
    log_debug("ctp_trader_init | api version | %s", CThostFtdcTraderApi::GetApiVersion());
	log_debug("ctp_trader_init | %s | %s | %s | %s", front_addr, broker, user, app_id);
    if(trader == NULL) {
        trader = ctp_trader_new();
    }
	assert(trader != NULL);

    strcpy(trader->front_addr, front_addr);
    strcpy(trader->broker, broker);
    strcpy(trader->user, user);
    strcpy(trader->password, password);
    strcpy(trader->app_id, app_id);
    strcpy(trader->auth_code, auth_code);
    trader->production_mode = true;

	return trader;
}

int ctp_trader_start(ctp_trader_t * trader) {
    if((trader->_spi != NULL) || (trader->_api !=NULL)) {
        log_debug("ctp_trader_start: already initialized");
        return 0;
    }
    if (!ctp_front_addr_ok(trader->front_addr))
        return 0;

    trader->state = CTPC_TRADER_DISCONNECTED;
    trader->front_id = 0;
    trader->session_id = 0;

    char flow[256];
    if (ctp_flow_path(flow, sizeof(flow), "ctp_trader", trader->broker, trader->user) != 0) {
        log_error("ctp_trader_start | flow path not ready, abort");
        return 0;
    }
    log_debug("ctp_trader_start | flow path %s | mode %s",
        flow, trader->production_mode ? "production" : "eval");

    ctp_stdio_init();
    CThostFtdcTraderApi * pTradeUserApi = create_trader_api<CThostFtdcTraderApi>(flow, trader->production_mode, 0); // 创建交易实例
    if (pTradeUserApi == NULL) {
        log_error("ctp_trader_start | CreateFtdcTraderApi failed");
        return 0;
    }
	CustomTradeSpi *pTradeSpi = new CustomTradeSpi;               // 创建交易回调实例

    pTradeSpi->_trader = trader;
    trader->_spi = (void *)pTradeSpi;
    trader->_api = (void *)pTradeUserApi;
	pTradeUserApi->RegisterSpi(pTradeSpi);                      // 注册事件类
	pTradeUserApi->SubscribePublicTopic(THOST_TERT_RESTART);    // 订阅公共流
	pTradeUserApi->SubscribePrivateTopic(THOST_TERT_RESTART);   // 订阅私有流
	pTradeUserApi->RegisterFront(trader->front_addr);              // 设置交易前置地址

	_api(trader)->Init();
    return 1;
}

int ctp_trader_stop(ctp_trader_t * trader) {
    log_debug("ctp_trader_stop");
    if(trader->_api) {
        _api(trader)->RegisterSpi(NULL);
        _api(trader)->Release();
        trader->_api = NULL;
    }
    if(trader->_spi) {
        delete _spi(trader);
        trader->_spi = NULL;
    }
    // Release() has returned, so no callback can queue anything more; what is
    // left belongs to the session that just ended.
    int dropped = ctp_trader_drain(trader);
    if (dropped > 0)
        log_debug("ctp_trader_stop | dropped %d pending messages", dropped);

    trader->state = CTPC_TRADER_DISCONNECTED;

    return 1;
}

} // end extern "C"