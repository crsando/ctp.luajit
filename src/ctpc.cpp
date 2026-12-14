#include <dlfcn.h>
#include <errno.h>
#include <limits.h>
#include <mutex>
#include <stdio.h>
#include <string>
#include <type_traits>
#include <unistd.h>
#include <unordered_map>
#include <sys/stat.h>

#include "string.h"
#include "stdlib.h"

#include "CustomMdSpi.h"
#include "CustomTradeSpi.h"

#include "assert.h"

extern "C" {
#include "log.h"
#include "ctp_stdio.h"
#include "ctpc.h"
}

// CTP 6.7.13+ merges production and evaluation APIs into one binary, selected
// by the trailing bIsProductionMode argument. Older headers (6.7.10) do not
// take that argument; detect the compiled header ABI so dlsym binds the exact
// symbol signature and refuses mismatched SDK binaries.
template <typename Api, typename = void>
struct md_has_production : std::false_type {};
template <typename Api>
struct md_has_production<Api, std::void_t<decltype(Api::CreateFtdcMdApi("", false, false, true))>>
    : std::true_type {};

template <typename Api, typename = void>
struct trader_has_production : std::false_type {};
template <typename Api>
struct trader_has_production<Api, std::void_t<decltype(Api::CreateFtdcTraderApi("", true))>>
    : std::true_type {};

namespace {

using GetApiVersionFn = const char *(*)(void);
using CreateMdApi6713Fn = CThostFtdcMdApi *(*)(const char *, bool, bool, bool);
using CreateMdApi6710Fn = CThostFtdcMdApi *(*)(const char *, bool, bool);
using CreateTraderApi6713Fn = CThostFtdcTraderApi *(*)(const char *, bool);
using CreateTraderApi6710Fn = CThostFtdcTraderApi *(*)(const char *);

struct SdkHandle {
    void *handle = nullptr;
    void *create_sym = nullptr;
    GetApiVersionFn get_version = nullptr;
    std::string path;
};

std::string libctpc_dir() {
    Dl_info info{};
    if (dladdr(reinterpret_cast<const void *>(&ctp_trader_start), &info) == 0 || info.dli_fname == nullptr)
        return {};
    std::string file = info.dli_fname;
    auto slash = file.find_last_of('/');
    return slash == std::string::npos ? std::string(".") : file.substr(0, slash);
}

std::string default_sdk_path(bool is_trader) {
    std::string dir = libctpc_dir();
    if (dir.empty())
        return {};
#ifdef __APPLE__
    const char *rel = is_trader
        ? "thosttraderapi_se.framework/Versions/A/thosttraderapi_se"
        : "thostmduserapi_se.framework/Versions/A/thostmduserapi_se";
#else
    const char *rel = is_trader ? "libthosttraderapi_se.so" : "libthostmduserapi_se.so";
#endif
    std::string installed = dir + "/provider/ctp/" + rel;
    struct stat st{};
    if (stat(installed.c_str(), &st) == 0)
        return installed;
    return dir + "/" + rel;
}

std::string resolve_sdk_path(const char *requested, bool is_trader) {
    std::string path = (requested && requested[0] != '\0') ? std::string(requested) : default_sdk_path(is_trader);
    if (path.empty())
        return {};
    while (path.size() > 1 && path.back() == '/')
        path.pop_back();
#ifdef __APPLE__
    struct stat st{};
    constexpr const char suffix[] = ".framework";
    constexpr size_t suffix_len = sizeof(suffix) - 1;
    if (path.size() > suffix_len && path.compare(path.size() - suffix_len, suffix_len, suffix) == 0 &&
        stat(path.c_str(), &st) == 0 && S_ISDIR(st.st_mode)) {
        auto slash = path.find_last_of('/');
        std::string stem = path.substr(slash == std::string::npos ? 0 : slash + 1,
            path.size() - (slash == std::string::npos ? 0 : slash + 1) - suffix_len);
        std::string versioned = path + "/Versions/A/" + stem;
        if (stat(versioned.c_str(), &st) == 0 && S_ISREG(st.st_mode)) {
            path = versioned;
        } else {
            path = path + "/" + stem;
        }
    }
#endif
    char canonical[PATH_MAX];
    if (realpath(path.c_str(), canonical) != nullptr)
        return std::string(canonical);
    return path;
}

bool load_sdk_library(const char *requested, bool is_trader, const char *create_symbol,
                      const char *version_symbol, SdkHandle &out) {
    std::string resolved = resolve_sdk_path(requested, is_trader);
    if (resolved.empty()) {
        log_error("ctpc | cannot resolve %s SDK path", is_trader ? "trader" : "md");
        return false;
    }

    static std::mutex cache_mutex;
    static std::unordered_map<std::string, void *> handles;

    std::lock_guard<std::mutex> lock(cache_mutex);
    void *handle = nullptr;
    auto it = handles.find(resolved);
    if (it != handles.end()) {
        handle = it->second;
    } else {
        handle = dlopen(resolved.c_str(), RTLD_NOW | RTLD_LOCAL);
        if (handle == nullptr) {
            const char *err = dlerror();
            log_error("ctpc | dlopen %s failed: %s", resolved.c_str(), err ? err : "unknown error");
            return false;
        }
        // Keep SDK handles resident for process lifetime: vendor SDKs have global
        // static state and background threads that are unsafe to dlclose().
        handles.emplace(resolved, handle);
        ctp_stdio_patch_library(resolved.c_str());
    }

    dlerror();
    void *create_sym = dlsym(handle, create_symbol);
    if (create_sym == nullptr) {
        const char *err = dlerror();
        log_error("ctpc | %s missing symbol %s: %s", resolved.c_str(), create_symbol,
            err ? err : "not found");
        return false;
    }
    void *version_sym = dlsym(handle, version_symbol);

    out.handle = handle;
    out.create_sym = create_sym;
    out.get_version = reinterpret_cast<GetApiVersionFn>(version_sym);
    out.path = resolved;
    return true;
}

CThostFtdcMdApi *create_md_api(const char *lib_path, const char *flow, bool production) {
    constexpr const char *create_sym = md_has_production<CThostFtdcMdApi>::value
        ? "_ZN15CThostFtdcMdApi15CreateFtdcMdApiEPKcbbb"
        : "_ZN15CThostFtdcMdApi15CreateFtdcMdApiEPKcbb";
    SdkHandle sdk;
    if (!load_sdk_library(lib_path, false, create_sym, "_ZN15CThostFtdcMdApi13GetApiVersionEv", sdk))
        return nullptr;
    if (sdk.get_version)
        log_debug("ctp_md_start | api version | %s | lib %s", sdk.get_version(), sdk.path.c_str());
    if constexpr (md_has_production<CThostFtdcMdApi>::value) {
        auto fn = reinterpret_cast<CreateMdApi6713Fn>(sdk.create_sym);
        return fn(flow, false, false, production);
    } else {
        if (!production)
            log_warn("ctp_md_start | evaluation mode requires CTP 6.7.13+; ignoring");
        auto fn = reinterpret_cast<CreateMdApi6710Fn>(sdk.create_sym);
        return fn(flow, false, false);
    }
}

CThostFtdcTraderApi *create_trader_api(const char *lib_path, const char *flow, bool production) {
    constexpr const char *create_sym = trader_has_production<CThostFtdcTraderApi>::value
        ? "_ZN19CThostFtdcTraderApi19CreateFtdcTraderApiEPKcb"
        : "_ZN19CThostFtdcTraderApi19CreateFtdcTraderApiEPKc";
    SdkHandle sdk;
    if (!load_sdk_library(lib_path, true, create_sym, "_ZN19CThostFtdcTraderApi13GetApiVersionEv", sdk))
        return nullptr;
    if (sdk.get_version)
        log_debug("ctp_trader_start | api version | %s | lib %s", sdk.get_version(), sdk.path.c_str());
    if constexpr (trader_has_production<CThostFtdcTraderApi>::value) {
        auto fn = reinterpret_cast<CreateTraderApi6713Fn>(sdk.create_sym);
        return fn(flow, production);
    } else {
        if (!production)
            log_warn("ctp_trader_start | evaluation mode requires CTP 6.7.13+; ignoring");
        auto fn = reinterpret_cast<CreateTraderApi6710Fn>(sdk.create_sym);
        return fn(flow);
    }
}

} // namespace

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
    int base_len = snprintf(out, n, "%s", base);
    if (base_len < 0 || (size_t)base_len >= n) {
        log_error("flow path | base too long: %s", base);
        return -1;
    }
    size_t len = (size_t)base_len;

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
    if (addr == NULL) {
        log_error("front address is NULL; expected protocol://host:port, e.g. tcp://host:port");
        return 0;
    }
    const char * p = strstr(addr, "://");
    if (p == NULL || p == addr || p[3] == '\0') {
        log_error("front address %s is not protocol://host:port, e.g. tcp://host:port", addr);
        return 0;
    }
    return 1;
}

static void ctp_copy_field(char * dst, size_t dst_size, const char * src, const char * field) {
    if (dst_size == 0)
        return;
    if (src == NULL) {
        dst[0] = '\0';
        return;
    }
    int n = snprintf(dst, dst_size, "%s", src);
    if (n < 0 || (size_t)n >= dst_size) {
        log_warn("ctpc | %s truncated to %zu bytes", field, dst_size - 1);
    }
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
	CThostFtdcMdApi * pMdUserApi = create_md_api(md->md_lib, flow, md->production_mode);   // 创建行情实例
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
    log_debug("ctp_md_init | %s | %s", front_addr ? front_addr : "", broker ? broker : "");
    if (md == NULL) {
        md = ctp_md_new();
        if (md == NULL)
            return NULL;
    }

    ctp_copy_field(md->front_addr, sizeof(md->front_addr), front_addr, "front_addr");
    ctp_copy_field(md->broker, sizeof(md->broker), broker, "broker");
    ctp_copy_field(md->user, sizeof(md->user), user, "user");

    md->_api = NULL;
    md->_spi = NULL;

	md->state = CTPC_MD_DISCONNECTED;
	md->production_mode = true;
	md->md_lib[0] = '\0';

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
	log_debug("ctp_trader_init | %s | %s | %s | %s",
        front_addr ? front_addr : "", broker ? broker : "",
        user ? user : "", app_id ? app_id : "");
    if(trader == NULL) {
        trader = ctp_trader_new();
        if (trader == NULL)
            return NULL;
    }

    ctp_copy_field(trader->front_addr, sizeof(trader->front_addr), front_addr, "front_addr");
    ctp_copy_field(trader->broker, sizeof(trader->broker), broker, "broker");
    ctp_copy_field(trader->user, sizeof(trader->user), user, "user");
    ctp_copy_field(trader->password, sizeof(trader->password), password, "password");
    ctp_copy_field(trader->app_id, sizeof(trader->app_id), app_id, "app_id");
    ctp_copy_field(trader->auth_code, sizeof(trader->auth_code), auth_code, "auth_code");
    trader->production_mode = true;
    trader->trader_lib[0] = '\0';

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
    CThostFtdcTraderApi * pTradeUserApi = create_trader_api(trader->trader_lib, flow, trader->production_mode); // 创建交易实例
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