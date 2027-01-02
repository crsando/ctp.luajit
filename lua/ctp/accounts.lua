local function load_accounts()
    local filepath = os.getenv("CTP_ACCOUNTS_FILE")
    if not filepath or filepath == "" then
        -- 获取家目录路径（兼容 Windows 和 Linux/macOS）
        local home = os.getenv("HOME") or os.getenv("USERPROFILE")
        if not home or home == "" then return nil end
        filepath = home .. "/.ctp.luajit/accounts.lua"
    end

    -- 加载文件（此时只编译不执行）
    local chunk, err = loadfile(filepath)
    if not chunk then
        error("failed loading: " .. tostring(err))
    end

    -- 执行文件，获取返回值
    local accounts = chunk()
    if type(accounts) ~= "table" then
        error(string.format("ctp.accounts: %s must return a table, got %s", filepath, type(accounts)))
    end
    return accounts
end

return load_accounts()