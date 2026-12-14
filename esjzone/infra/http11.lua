-- Non-blocking HTTP/1.1 Keep-Alive + bounded streaming gzip/deflate + strict TLS transport.
-- Shares a single monotonic deadline across TCP connect, TLS handshake, request send,
-- response framing, and streaming decompression; supports cooperative yielding & cancellation.
local Telemetry = require("esjzone.infra.telemetry")
local Zlib = require("esjzone.infra.zlib_stream")

local Http11 = {}

local DEFAULT_TIMEOUT = 30
local DEFAULT_MAX_BYTES = 4 * 1024 * 1024
local MAX_HEADER_BYTES = 65536
local MAX_HEADER_LINES = 256
local MAX_TRAILER_BYTES = 8192
local MAX_INTERIM = 4
local READ_CHUNK = 16384

local function fail(code, message, retryable)
    return nil, {code = code, message = message, retryable = retryable or false}
end

local function trim(s)
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function default_clock()
    return Telemetry.monotonicNow() or Telemetry.now()
end

function Http11.hostnameMatches(host, names)
    if type(host) ~= "string" then return false end
    host = host:lower()
    for _, name in ipairs(names or {}) do
        if type(name) == "string" and not name:find("[%z\r\n]") then
            name = name:lower()
            if name == host then return true end
            local suffix = name:match("^%*%.([%w%.%-]+)$")
            if suffix and suffix:find("%.") then
                local label, remaining = host:match("^([^.]+)%.(.+)$")
                if label and remaining == suffix then return true end
            end
        end
    end
    return false
end

local function has_connection_token(val, target)
    if type(val) ~= "string" then return false end
    target = target:lower()
    for tok in val:lower():gmatch("[^,%s]+") do
        if tok == target then return true end
    end
    return false
end

local function ca_file(configured)
    if configured then
        local f = io.open(configured, "rb")
        if f then f:close(); return configured end
        return nil
    end
    for _, name in ipairs({
        "data/ca-bundle.crt",
        "common/ca-certificates.crt",
        "data/ca-certificates.crt",
        "/etc/ssl/certs/ca-certificates.crt",
    }) do
        local f = io.open(name, "rb")
        if f then f:close(); return name end
    end
    return nil
end

-- Connection pool: max 1 idle socket per (origin, lane, cafile, connect_ip), bounded total idle sockets.
local Pool = {}
Pool.__index = Pool

function Http11.newPool(opts)
    opts = opts or {}
    return setmetatable({
        _entries = {},   -- key -> entry
        _idle_ttl = tonumber(opts.idle_ttl) or 30,
        _max_idle = tonumber(opts.max_idle) or 4,
        _clock = opts.clock or default_clock,
        _connects = 0,
        _reuses = 0,
        _stale_discards = 0,
    }, Pool)
end

local function close_entry(entry)
    if entry and entry.sock then
        pcall(entry.sock.close, entry.sock)
        entry.sock = nil
    end
end

function Pool:evictExpired(now)
    now = now or self._clock()
    for k, entry in pairs(self._entries) do
        if now - entry.idle_since >= self._idle_ttl then
            self._entries[k] = nil
            close_entry(entry)
        end
    end
end

function Pool:acquire(key, select_fn, now)
    now = now or self._clock()
    self:evictExpired(now)
    local entry = self._entries[key]
    if not entry then return nil end
    self._entries[key] = nil
    -- Non-blocking readability peek BEFORE sending any byte: if readable while idle,
    -- peer already closed (EOF/FIN/RST) or sent unsolicited bytes -> discard cleanly.
    if select_fn and entry.sock then
        local readable = select_fn({entry.sock}, nil, 0)
        if readable and readable[1] ~= nil then
            close_entry(entry)
            self._stale_discards = self._stale_discards + 1
            return nil
        end
    end
    self._reuses = self._reuses + 1
    return entry
end

function Pool:release(key, entry, now)
    now = now or self._clock()
    self:evictExpired(now)
    if self._entries[key] then
        close_entry(self._entries[key])
        self._entries[key] = nil
    end
    local count, oldest_key, oldest_ts = 0, nil, nil
    for k, existing in pairs(self._entries) do
        count = count + 1
        if not oldest_ts or existing.idle_since < oldest_ts then
            oldest_key, oldest_ts = k, existing.idle_since
        end
    end
    if count >= self._max_idle and oldest_key then
        close_entry(self._entries[oldest_key])
        self._entries[oldest_key] = nil
    end
    entry.idle_since = now
    entry.buf = ""
    self._entries[key] = entry
end

function Pool:closeLane(lane)
    for k, entry in pairs(self._entries) do
        if entry.lane == lane then
            self._entries[k] = nil
            close_entry(entry)
        end
    end
end

function Pool:closeAll()
    for k, entry in pairs(self._entries) do
        self._entries[k] = nil
        close_entry(entry)
    end
end

function Pool:stats()
    local idle = 0
    for _ in pairs(self._entries) do idle = idle + 1 end
    return {
        idle = idle,
        connects = self._connects,
        reuses = self._reuses,
        stale_discards = self._stale_discards,
    }
end

local function parse_url(url)
    if type(url) ~= "string" or #url > 8192 or url:find("[%z\r\n%s]") then return nil end
    local scheme, authority, path = url:match("^(https?)://([^/]+)(/.*)$")
    if not scheme then
        scheme, authority = url:match("^(https?)://([^/]+)$")
        path = "/"
    end
    if not scheme or not authority then return nil end
    local host, port_str = authority:match("^([^:]+):(%d+)$")
    local port
    if host then
        port = tonumber(port_str)
        if not port or port < 1 or port > 65535 then return nil end
    else
        host = authority
        port = scheme == "https" and 443 or 80
    end
    if host == "" or host:find("[:@]") then return nil end
    local default_port = (scheme == "https" and 443) or 80
    local host_header = port == default_port and host or (host .. ":" .. tostring(port))
    return {
        scheme = scheme,
        host = host,
        port = port,
        host_header = host_header,
        path = path,
        origin = scheme .. "://" .. host_header,
    }
end

local function wait_io(sock, want_read, want_write, deadline, clock, select_fn, is_cancelled, on_wait)
    if is_cancelled and is_cancelled() then return fail("CANCELLED", "請求已取消") end
    local rem = deadline - clock()
    if rem <= 0 then return fail("TIMEOUT", "等待網站回應逾時，請稍後重試", true) end
    if on_wait then
        local ok, err = on_wait(sock, want_read, want_write, deadline)
        if not ok then return nil, err or {code = "CANCELLED", message = "請求已取消", retryable = false} end
        if is_cancelled and is_cancelled() then return fail("CANCELLED", "請求已取消") end
        if deadline - clock() <= 0 then return fail("TIMEOUT", "等待網站回應逾時，請稍後重試", true) end
        return true
    end
    if not select_fn then
        return fail("TIMEOUT", "等待網站回應逾時，請稍後重試", true)
    end
    local step = math.min(rem, 0.25)
    local r = want_read and {sock} or nil
    local w = want_write and {sock} or nil
    select_fn(r, w, step)
    if is_cancelled and is_cancelled() then return fail("CANCELLED", "請求已取消") end
    if deadline - clock() <= 0 then return fail("TIMEOUT", "等待網站回應逾時，請稍後重試", true) end
    return true
end

local function dial_connection(target, opts, deadline, clock, socket_mod, ssl_mod)
    local select_fn = socket_mod.select
    local is_cancelled = opts.is_cancelled
    local on_wait = opts.on_wait
    local connect_host = opts.connect_ip or target.host
    local is_v6 = opts.connect_ip and opts.connect_ip:find(":", 1, true) ~= nil
    local tcp = (is_v6 and socket_mod.tcp6 or socket_mod.tcp)()
    if not tcp then return fail("NETWORK_OFFLINE", "無法建立網路連線", true) end
    tcp:settimeout(0)

    local ok_c, err_c = tcp:connect(connect_host, target.port)
    if not ok_c then
        if err_c == "timeout" or err_c == "Operation already in progress" or err_c == "in progress" then
            while true do
                local w_ok, w_err = wait_io(tcp, false, true, deadline, clock, select_fn, is_cancelled, on_wait)
                if not w_ok then pcall(tcp.close, tcp); return nil, w_err end
                local ok2, err2 = tcp:connect(connect_host, target.port)
                if ok2 or err2 == "already connected" then
                    break
                elseif err2 ~= "timeout" and err2 ~= "Operation already in progress" and err2 ~= "in progress" then
                    pcall(tcp.close, tcp)
                    return fail("NETWORK_OFFLINE", "網路連線失敗：" .. tostring(err2), true)
                end
            end
        else
            pcall(tcp.close, tcp)
            return fail("NETWORK_OFFLINE", "網路連線失敗：" .. tostring(err_c), true)
        end
    end

    local sock = tcp
    if target.scheme == "https" then
        local cf = ca_file(opts.cafile)
        if not cf then
            pcall(tcp.close, tcp)
            return fail("TLS_UNAVAILABLE", "找不到受信任 CA 憑證；未發送憑據")
        end
        local wrapped, we = ssl_mod.wrap(tcp, {
            mode = "client",
            verify = "peer",
            cafile = cf,
            protocol = "any",
            options = {"all", "no_sslv2", "no_sslv3", "no_tlsv1", "no_tlsv1_1"},
        })
        if not wrapped then
            pcall(tcp.close, tcp)
            return fail("TLS_VERIFY_FAILED", "TLS 初始化失敗：" .. tostring(we))
        end
        sock = wrapped
        sock:settimeout(0)
        if type(sock.sni) == "function" then sock:sni(target.host) end
        while true do
            if is_cancelled and is_cancelled() then pcall(sock.close, sock); return fail("CANCELLED", "請求已取消") end
            local h_ok, h_err = sock:dohandshake()
            if h_ok then break end
            if h_err == "wantread" or h_err == "wantwrite" then
                local w_ok, w_err = wait_io(sock, h_err == "wantread", h_err == "wantwrite", deadline, clock, select_fn, is_cancelled, on_wait)
                if not w_ok then pcall(sock.close, sock); return nil, w_err end
            else
                pcall(sock.close, sock)
                local msg = tostring(h_err)
                if msg:find("certificate", 1, true) or msg:find("verify", 1, true) or msg:find("ssl", 1, true) then
                    return fail("TLS_VERIFY_FAILED", "TLS 憑證或主機名稱驗證失敗")
                end
                if msg:find("timeout", 1, true) then
                    return fail("TIMEOUT", "等待網站回應逾時，請稍後重試", true)
                end
                return fail("NETWORK_OFFLINE", "TLS 握手失敗：" .. msg, true)
            end
        end
        local cert = type(sock.getpeercertificate) == "function" and sock:getpeercertificate() or nil
        local ext = cert and type(cert.extensions) == "function" and cert:extensions() or nil
        local names = ext and ext["2.5.29.17"]
        if not Http11.hostnameMatches(target.host, names and names.dNSName) then
            pcall(sock.close, sock)
            return fail("TLS_VERIFY_FAILED", "TLS 憑證或主機名稱驗證失敗")
        end
    end

    Telemetry.count("http_connects")
    if opts.pool then opts.pool._connects = opts.pool._connects + 1 end
    return {sock = sock, buf = "", lane = opts.lane or "anon"}
end

local function send_all(sock, data, deadline, clock, select_fn, is_cancelled, on_wait)
    local pos, len = 1, #data
    while pos <= len do
        if is_cancelled and is_cancelled() then return nil, {code = "CANCELLED", message = "請求已取消", retryable = false} end
        if deadline - clock() <= 0 then return nil, {code = "TIMEOUT", message = "等待網站回應逾時，請稍後重試", retryable = true} end
        local sent, err, partial = sock:send(data, pos, len)
        if sent then
            pos = sent + 1
        else
            if partial and partial >= pos then pos = partial + 1 end
            if err == "timeout" or err == "wantwrite" or err == "wantread" then
                local w_ok, w_err = wait_io(sock, err == "wantread", err ~= "wantread", deadline, clock, select_fn, is_cancelled, on_wait)
                if not w_ok then return nil, w_err end
            else
                return nil, err or "closed"
            end
        end
    end
    return true
end

-- Non-blocking read of available bytes (up to READ_CHUNK) into entry.buf.
-- Checks cancellation & shared monotonic deadline on EVERY iteration (even on continuous data).
local function read_more(entry, deadline, clock, select_fn, is_cancelled, on_wait)
    local sock = entry.sock
    while true do
        if is_cancelled and is_cancelled() then return fail("CANCELLED", "請求已取消") end
        if deadline - clock() <= 0 then return fail("TIMEOUT", "等待網站回應逾時，請稍後重試", true) end
        local data, err, partial = sock:receive(READ_CHUNK)
        if is_cancelled and is_cancelled() then return fail("CANCELLED", "請求已取消") end
        if deadline - clock() <= 0 then return fail("TIMEOUT", "等待網站回應逾時，請稍後重試", true) end
        local got = data or partial
        if got and #got > 0 then
            entry.buf = entry.buf .. got
            entry.rx_bytes = (entry.rx_bytes or 0) + #got
            Telemetry.count("http_wire_bytes", #got)
            return #got
        end
        if err == "closed" then
            return 0
        elseif err == "timeout" or err == "wantread" or err == "wantwrite" then
            local w_ok, w_err = wait_io(sock, err ~= "wantwrite", err == "wantwrite", deadline, clock, select_fn, is_cancelled, on_wait)
            if not w_ok then return nil, w_err end
        else
            return fail("NETWORK_OFFLINE", "讀取回應失敗：" .. tostring(err), true)
        end
    end
end

local function read_line(entry, max_len, deadline, clock, select_fn, is_cancelled, on_wait)
    while true do
        local nl = entry.buf:find("\r\n", 1, true)
        if nl then
            if nl - 1 > max_len then return fail("HTTP_PROTOCOL_ERROR", "回應標頭行過長") end
            local line = entry.buf:sub(1, nl - 1)
            entry.buf = entry.buf:sub(nl + 2)
            return line
        end
        if #entry.buf > max_len + 2 then
            return fail("HTTP_PROTOCOL_ERROR", "回應標頭行過長")
        end
        local n, err = read_more(entry, deadline, clock, select_fn, is_cancelled, on_wait)
        if not n then return nil, err end
        if n == 0 then return nil, "eof" end
    end
end

local function read_response_head(entry, deadline, clock, select_fn, is_cancelled, on_wait)
    for _ = 1, MAX_INTERIM + 1 do
        local status_line, se = read_line(entry, 8192, deadline, clock, select_fn, is_cancelled, on_wait)
        if not status_line then return nil, se end
        local ver, code_str = status_line:match("^HTTP/(%d%.%d) (%d%d%d)")
        local status = code_str and tonumber(code_str)
        if not ver or not status then
            return fail("HTTP_PROTOCOL_ERROR", "無效的 HTTP 狀態列")
        end
        local headers, raw_cl, raw_te, raw_ce = {}, {}, {}, {}
        local header_bytes, header_lines = #status_line + 2, 0
        while true do
            local line, le = read_line(entry, 16384, deadline, clock, select_fn, is_cancelled, on_wait)
            if not line then
                if le == "eof" then return fail("NETWORK_OFFLINE", "回應標頭未完整結束", true) end
                return nil, le
            end
            header_bytes = header_bytes + #line + 2
            if header_bytes > MAX_HEADER_BYTES then return fail("HTTP_PROTOCOL_ERROR", "回應標頭超過容量上限") end
            if line == "" then break end
            header_lines = header_lines + 1
            if header_lines > MAX_HEADER_LINES then return fail("HTTP_PROTOCOL_ERROR", "回應標頭數量超過上限") end
            local k, v = line:match("^([^:%s]+):%s*(.-)%s*$")
            if not k or line:find("%z") then return fail("HTTP_PROTOCOL_ERROR", "無效的回應標頭") end
            local lk = k:lower()
            if lk == "set-cookie" then
                if type(headers["set-cookie"]) ~= "table" then headers["set-cookie"] = {} end
                headers["set-cookie"][#headers["set-cookie"] + 1] = v
            else
                if lk == "content-length" then raw_cl[#raw_cl + 1] = v
                elseif lk == "transfer-encoding" then raw_te[#raw_te + 1] = v
                elseif lk == "content-encoding" then raw_ce[#raw_ce + 1] = v end
                if headers[lk] == nil then headers[lk] = v
                else headers[lk] = headers[lk] .. ", " .. v end
            end
        end
        -- Reject 101 Switching Protocols (upgraded socket cannot stay on HTTP/1.1 pool); skip other 1xx interim heads.
        if status == 101 then
            return fail("HTTP_PROTOCOL_ERROR", "不支援 HTTP 協定升級 (101)")
        end
        if not (status >= 100 and status < 200) then
            return {
                version = ver,
                status = status,
                headers = headers,
                raw_cl = raw_cl,
                raw_te = raw_te,
                raw_ce = raw_ce,
            }
        end
    end
    return fail("HTTP_PROTOCOL_ERROR", "過多的 1xx 中繼回應")
end

local function parse_framing(head, method)
    if method == "HEAD" or head.status == 204 or head.status == 304 or (head.status >= 100 and head.status < 200) then
        return {mode = "none"}
    end
    if #head.raw_te > 0 and #head.raw_cl > 0 then
        return fail("HTTP_PROTOCOL_ERROR", "同時包含 Transfer-Encoding 與 Content-Length")
    end
    if #head.raw_te > 0 then
        local te = trim(table.concat(head.raw_te, ",")):lower()
        if te ~= "chunked" then
            return fail("HTTP_PROTOCOL_ERROR", "不支援的 Transfer-Encoding：" .. te)
        end
        return {mode = "chunked"}
    end
    if #head.raw_cl > 0 then
        local cl_val
        for _, raw in ipairs(head.raw_cl) do
            if trim(raw) == "" then return fail("HTTP_PROTOCOL_ERROR", "空的 Content-Length 標頭") end
            local saw_part = false
            for part in raw:gmatch("[^,]+") do
                saw_part = true
                local t = trim(part)
                if not t:match("^%d+$") then return fail("HTTP_PROTOCOL_ERROR", "無效的 Content-Length") end
                local n = tonumber(t)
                if not n or n < 0 then return fail("HTTP_PROTOCOL_ERROR", "無效的 Content-Length") end
                if cl_val ~= nil and cl_val ~= n then
                    return fail("HTTP_PROTOCOL_ERROR", "衝突的 Content-Length 標頭")
                end
                cl_val = n
            end
            if not saw_part then return fail("HTTP_PROTOCOL_ERROR", "無效的 Content-Length") end
        end
        if cl_val == nil then return fail("HTTP_PROTOCOL_ERROR", "無效的 Content-Length") end
        return {mode = "length", length = cl_val}
    end
    return {mode = "eof"}
end

-- Sole owner of outgoing request framing: rejects Transfer-Encoding and conflicting
-- case-insensitive framing headers, and always emits Content-Length derived solely from actual body.
local function build_request_bytes(target, method, headers, body, keep_alive, allow_gzip)
    if type(method) ~= "string" or not method:match("^[A-Z]+$") then
        return fail("INVALID_REQUEST", "無效 HTTP 方法")
    end
    if body ~= nil and type(body) ~= "string" then
        return fail("INVALID_REQUEST", "請求主體必須為字串")
    end
    local lines = {method .. " " .. target.path .. " HTTP/1.1", "Host: " .. target.host_header}
    local seen_lower = {host = true}
    local has_conn, has_ae = false, false
    local body_len = body and #body or 0
    for k, v in pairs(headers or {}) do
        local ks, vs = tostring(k), tostring(v)
        if ks == "" or ks:find("[:%z\r\n%s]") or vs:find("[%z\r\n]") then
            return fail("INVALID_HEADER", "無效請求標頭")
        end
        local lk = ks:lower()
        if lk == "transfer-encoding" then
            return fail("INVALID_HEADER", "不允許手動指定 Transfer-Encoding")
        elseif lk == "content-length" then
            local n = tonumber(trim(vs))
            if not n or n ~= body_len or not trim(vs):match("^%d+$") then
                return fail("INVALID_HEADER", "Content-Length 與實際主體長度不一致")
            end
            -- Drop caller header; serializer emits one authoritative Content-Length below.
        elseif lk ~= "host" then
            if seen_lower[lk] and (lk == "connection" or lk == "accept-encoding" or lk == "upgrade") then
                return fail("INVALID_HEADER", "重複的請求控制標頭：" .. lk)
            end
            if lk == "upgrade" then
                return fail("INVALID_HEADER", "不允許請求協定升級")
            end
            seen_lower[lk] = true
            if lk == "connection" then has_conn = true
            elseif lk == "accept-encoding" then has_ae = true end
            lines[#lines + 1] = ks .. ": " .. vs
        end
    end
    if not has_conn then
        lines[#lines + 1] = "Connection: " .. (keep_alive and "keep-alive" or "close")
    end
    if not has_ae then
        local ae = (allow_gzip and Zlib.available()) and "gzip, deflate" or "identity"
        lines[#lines + 1] = "Accept-Encoding: " .. ae
    end
    if body ~= nil then
        lines[#lines + 1] = "Content-Length: " .. tostring(body_len)
    end
    return table.concat(lines, "\r\n") .. "\r\n\r\n" .. (body or "")
end

local function execute_once(entry, method, req_bytes, opts, deadline, clock, select_fn)
    local is_cancelled = opts.is_cancelled
    local on_wait = opts.on_wait
    local max_bytes = opts.max_bytes or DEFAULT_MAX_BYTES
    local allow_gzip = opts.allow_gzip == true and Zlib.available()

    entry.rx_bytes = 0
    local sent_ok, sent_err = send_all(entry.sock, req_bytes, deadline, clock, select_fn, is_cancelled, on_wait)
    if not sent_ok then
        if type(sent_err) == "table" then return nil, sent_err, false end
        return nil, {code = "NETWORK_OFFLINE", message = "傳送請求失敗：" .. tostring(sent_err), retryable = true}, true
    end

    local head, head_err = read_response_head(entry, deadline, clock, select_fn, is_cancelled, on_wait)
    if not head then
        if head_err == "eof" then
            -- Retry stale keep-alive ONLY when zero response bytes were received before EOF.
            local untouched = (entry.rx_bytes or 0) == 0
            return nil, {code = "NETWORK_OFFLINE", message = "連線已提前關閉", retryable = true}, untouched
        end
        return nil, head_err, false
    end

    local framing, fe = parse_framing(head, method)
    if not framing then return nil, fe, false end

    -- Validate Content-Encoding strictly.
    local encoding = "identity"
    if #head.raw_ce > 0 then
        local ce_raw = trim(table.concat(head.raw_ce, ",")):lower()
        if ce_raw == "" or ce_raw == "identity" then
            encoding = "identity"
        elseif (ce_raw == "gzip" or ce_raw == "x-gzip") and allow_gzip then
            encoding = "gzip"
        elseif ce_raw == "deflate" and allow_gzip then
            encoding = "deflate"
        elseif opts.allow_raw_unknown_encoding == true and not allow_gzip
            and ce_raw ~= "gzip" and ce_raw ~= "x-gzip" and ce_raw ~= "deflate" then
            -- Some image hosts (e.g. meee.com.tw) send spurious Content-Encoding headers like
            -- "base64" on raw JPEG bytes even for Accept-Encoding: identity; callers must verify
            -- the image file signature afterward.
            encoding = "identity"
        else
            return nil, {code = "UNSUPPORTED_ENCODING", message = "不支援的回應壓縮格式：" .. ce_raw, retryable = false}, false
        end
    end

    local chunks = opts.sink and nil or {}
    local decoded_bytes = 0
    local function deliver_plain(str)
        if #str == 0 then return true end
        decoded_bytes = decoded_bytes + #str
        if decoded_bytes > max_bytes then
            return fail("RESPONSE_TOO_LARGE", "網站回應超過容量限制")
        end
        Telemetry.count("http_decoded_bytes", #str)
        if opts.sink then
            local ok, se = opts.sink(str)
            if not ok then return nil, type(se) == "table" and se or {code = "SINK_FAILED", message = tostring(se or "sink error"), retryable = false} end
            return true
        end
        chunks[#chunks + 1] = str
        return true
    end

    local inflater
    if encoding ~= "identity" and framing.mode ~= "none" then
        local inf, ie = Zlib.newInflater({
            encoding = encoding,
            max_in = max_bytes,
            max_out = max_bytes,
            deadline = deadline,
            clock = clock,
        })
        if not inf then return nil, ie, false end
        inflater = inf
    end

    local wire_body_bytes = 0
    local function feed_body(slice)
        if #slice == 0 then return true end
        wire_body_bytes = wire_body_bytes + #slice
        if wire_body_bytes > max_bytes then
            if inflater then inflater:close() end
            return fail("RESPONSE_TOO_LARGE", "網站回應超過容量限制")
        end
        if inflater then
            return inflater:push(slice, deliver_plain)
        end
        return deliver_plain(slice)
    end

    local explicit_complete = false
    if framing.mode == "none" then
        explicit_complete = true
    elseif framing.mode == "length" then
        if framing.length > max_bytes then
            if inflater then inflater:close() end
            return nil, {code = "RESPONSE_TOO_LARGE", message = "網站回應超過容量限制", retryable = false}, false
        end
        local rem = framing.length
        while rem > 0 do
            if #entry.buf == 0 then
                local n, re = read_more(entry, deadline, clock, select_fn, is_cancelled, on_wait)
                if not n then if inflater then inflater:close() end; return nil, re, false end
                if n == 0 then
                    if inflater then inflater:close() end
                    return nil, {code = "NETWORK_OFFLINE", message = "回應主體不完整（提前斷線）", retryable = true}, false
                end
            end
            local take = math.min(rem, #entry.buf)
            local slice = entry.buf:sub(1, take)
            entry.buf = take < #entry.buf and entry.buf:sub(take + 1) or ""
            rem = rem - take
            local ok_f, fe2 = feed_body(slice)
            if not ok_f then return nil, fe2, false end
        end
        explicit_complete = true
    elseif framing.mode == "chunked" then
        while true do
            local size_line, sle = read_line(entry, 1024, deadline, clock, select_fn, is_cancelled, on_wait)
            if not size_line then
                if inflater then inflater:close() end
                if sle == "eof" then return nil, {code = "NETWORK_OFFLINE", message = "分塊回應不完整", retryable = true}, false end
                return nil, sle, false
            end
            local hex = size_line:match("^%s*([%x]+)")
            if not hex or #hex > 8 then
                if inflater then inflater:close() end
                return nil, {code = "HTTP_PROTOCOL_ERROR", message = "無效的分塊長度"}, false
            end
            local rest_ext = size_line:sub(#(size_line:match("^%s*[%x]+")) + 1)
            if rest_ext ~= "" and not rest_ext:match("^%s*;") and not rest_ext:match("^%s*$") then
                if inflater then inflater:close() end
                return nil, {code = "HTTP_PROTOCOL_ERROR", message = "無效的分塊延伸語法"}, false
            end
            local chunk_size = tonumber(hex, 16)
            if chunk_size == 0 then
                -- Read trailing headers up to empty line.
                local trailer_bytes = 0
                while true do
                    local tl, tle = read_line(entry, 4096, deadline, clock, select_fn, is_cancelled, on_wait)
                    if not tl then
                        if inflater then inflater:close() end
                        if tle == "eof" then return nil, {code = "NETWORK_OFFLINE", message = "分塊結尾不完整", retryable = true}, false end
                        return nil, tle, false
                    end
                    trailer_bytes = trailer_bytes + #tl + 2
                    if trailer_bytes > MAX_TRAILER_BYTES then
                        if inflater then inflater:close() end
                        return nil, {code = "HTTP_PROTOCOL_ERROR", message = "分塊尾標過長"}, false
                    end
                    if tl == "" then break end
                end
                explicit_complete = true
                break
            end
            if wire_body_bytes + chunk_size > max_bytes then
                if inflater then inflater:close() end
                return nil, {code = "RESPONSE_TOO_LARGE", message = "網站回應超過容量限制"}, false
            end
            local rem = chunk_size
            while rem > 0 do
                if #entry.buf == 0 then
                    local n, re = read_more(entry, deadline, clock, select_fn, is_cancelled, on_wait)
                    if not n then if inflater then inflater:close() end; return nil, re, false end
                    if n == 0 then
                        if inflater then inflater:close() end
                        return nil, {code = "NETWORK_OFFLINE", message = "分塊資料不完整", retryable = true}, false
                    end
                end
                local take = math.min(rem, #entry.buf)
                local slice = entry.buf:sub(1, take)
                entry.buf = take < #entry.buf and entry.buf:sub(take + 1) or ""
                rem = rem - take
                local ok_f, fe2 = feed_body(slice)
                if not ok_f then return nil, fe2, false end
            end
            -- Every non-zero chunk MUST be terminated by CRLF.
            while #entry.buf < 2 do
                local n, re = read_more(entry, deadline, clock, select_fn, is_cancelled, on_wait)
                if not n then if inflater then inflater:close() end; return nil, re, false end
                if n == 0 then
                    if inflater then inflater:close() end
                    return nil, {code = "NETWORK_OFFLINE", message = "分塊結尾缺少換行", retryable = true}, false
                end
            end
            if entry.buf:sub(1, 2) ~= "\r\n" then
                if inflater then inflater:close() end
                return nil, {code = "HTTP_PROTOCOL_ERROR", message = "分塊結尾格式錯誤"}, false
            end
            entry.buf = entry.buf:sub(3)
        end
    else -- framing.mode == "eof"
        while true do
            if #entry.buf > 0 then
                local slice = entry.buf
                entry.buf = ""
                local ok_f, fe2 = feed_body(slice)
                if not ok_f then return nil, fe2, false end
            end
            local n, re = read_more(entry, deadline, clock, select_fn, is_cancelled, on_wait)
            if not n then if inflater then inflater:close() end; return nil, re, false end
            if n == 0 then break end
        end
    end

    if inflater then
        local ok_fin, fin_err = inflater:finish()
        if not ok_fin then return nil, fin_err, false end
        -- Mark decompressed response as identity so downstream validators know it's decoded.
        head.headers["content-encoding"] = "identity"
    end

    local req_close = has_connection_token(opts.headers and (opts.headers.Connection or opts.headers.connection), "close")
    local res_close = has_connection_token(head.headers.connection, "close")
    local upgraded = head.status == 101 or has_connection_token(head.headers.connection, "upgrade") or head.headers.upgrade ~= nil
    local can_reuse = opts.keep_alive == true
        and head.version == "1.1"
        and explicit_complete
        and not req_close
        and not res_close
        and not upgraded
        and #entry.buf == 0

    return {
        status = head.status,
        headers = head.headers,
        body = chunks and table.concat(chunks) or "",
        wire_bytes = wire_body_bytes,
        decoded_bytes = decoded_bytes,
        reusable = can_reuse,
    }, nil, false
end

function Http11.request(opts)
    opts = opts or {}
    local socket_mod = opts.socket_mod or require("socket")
    local ssl_mod = opts.ssl_mod
    local clock = opts.clock or default_clock
    local method = (opts.method or "GET"):upper()
    local target = parse_url(opts.url)
    if not target then return fail("INVALID_URL", "無效請求網址") end

    -- Never send credentials through an unverified socket.http proxy.
    local loaded_http = package.loaded["socket.http"]
    if opts.proxy or (type(loaded_http) == "table" and loaded_http.PROXY) then
        return fail("UNSUPPORTED_PROXY", "尚未實作驗證目標的 TLS 代理連線，未發送憑據")
    end

    if target.scheme == "https" and not ssl_mod then
        ssl_mod = require("ssl")
    end

    local keep_alive = opts.keep_alive == true
    local allow_gzip = opts.allow_gzip == true
    local req_bytes, req_err = build_request_bytes(target, method, opts.headers, opts.body, keep_alive, allow_gzip)
    if not req_bytes then return nil, req_err end

    local timeout = tonumber(opts.timeout) or DEFAULT_TIMEOUT
    local deadline = opts.deadline or (clock() + timeout)
    local lane = opts.lane or "anon"
    local pool = keep_alive and opts.pool or nil
    local pool_key = target.origin .. "\0" .. lane .. "\0" .. tostring(opts.cafile or "") .. "\0" .. tostring(opts.connect_ip or "")
    local idempotent = (method == "GET" or method == "HEAD")

    Telemetry.count("http_requests")

    for attempt = 1, 2 do
        local entry, reused
        if pool and attempt == 1 then
            entry = pool:acquire(pool_key, socket_mod.select, clock())
            if entry then
                reused = true
                Telemetry.count("http_pool_reuses")
            end
        end
        if not entry then
            local dialed, de = dial_connection(target, opts, deadline, clock, socket_mod, ssl_mod)
            if not dialed then return nil, de end
            entry = dialed
            reused = false
        end

        local res, err, retry_stale = execute_once(entry, method, req_bytes, opts, deadline, clock, socket_mod.select)
        if res then
            if pool and res.reusable then
                pool:release(pool_key, entry, clock())
            else
                close_entry(entry)
            end
            res.reused = reused
            return res
        end

        close_entry(entry)
        -- Only retry an idempotent request when a reused pooled socket died before response bytes.
        if not (reused and retry_stale and idempotent and attempt == 1 and clock() < deadline) then
            return nil, err
        end
    end
end

return Http11
