-- One place that turns error codes into short Simplified Chinese messages the user can act on.
-- Raw protocol text (English, Traditional Chinese from the site, server bodies) never reaches
-- the screen unless no mapping exists and the message is already plain Chinese.
local M = {}

M.BY_CODE = {
    TIMEOUT = "连接超时，请检查网络后重试",
    NETWORK_OFFLINE = "当前没有网络，请联网后重试",
    AUTH_REQUIRED = "登录已失效，请重新登录",
    AUTH_REJECTED = "登录失败，请检查账号和密码",
    INVALID_ACCOUNT = "账号信息无效，请重新登录",
    COMMENT_REJECTED = "评论未能发送，网站拒绝了这条评论",
    INCOMPLETE_CHAPTER = "章节内容不完整，请重试",
    INCOMPLETE_ASSETS = "章节插图不完整，请重试",
    ASSET_TOO_LARGE = "插图过大，无法离线保存",
    ASSET_UNSUPPORTED = "包含不支持的插图格式",
    UNSUPPORTED_ASSET = "包含不支持的插图格式",
    DEPENDENCY_MISSING = "缺少运行组件，请重新安装插件",
    UNSUPPORTED = "暂不支持该操作",
    RENDITION_CONFLICT = "离线文件冲突，请重新下载",
    PUBLICATION_CONFLICT = "离线文件冲突，请重新下载",
    EXPIRED = "登录已过期，请重新登录",
    RATE_LIMITED = "访问太频繁，请稍后再试",
    CHALLENGE_REQUIRED = "网站要求验证，请稍后再试或在浏览器中完成验证",
    PARSE_CHANGED = "网站页面结构有变化，暂时无法读取",
    PARSE_TRUNCATED = "网页内容不完整，请重试",
    PARSE_TOO_COMPLEX = "网页内容过于复杂，无法读取",
    RESPONSE_TOO_LARGE = "网页内容过大，无法读取",
    DETAIL_TOO_LARGE = "作品详情过大，无法读取",
    CHAPTER_TOO_LARGE = "章节内容过大，无法离线保存",
    HTTP_PROTOCOL_ERROR = "网站响应异常，请稍后重试",
    REMOTE_UNKNOWN = "网站返回了无法识别的结果，请稍后重试",
    DISK_FULL = "存储空间不足，请清理后重试",
    STORAGE_WRITE = "写入存储失败，请检查剩余空间",
    STORAGE_BUSY = "存储正忙，请稍后重试",
    BUSY = "存储正忙，请稍后重试",
    DB_CORRUPT = "本地数据已损坏，请在设置中清理缓存",
    STORAGE_INVALID = "本地数据无法读取",
    SCHEMA_UNSUPPORTED = "本地数据版本不受支持",
    NOT_FOUND = "内容不存在或已被删除",
    NOT_CACHED = "该章节没有离线副本，请联网后重试",
    PASSWORD_REQUIRED = "该章节需要密码",
    EMPTY_CHAPTER = "章节内容为空",
    EMPTY_CONTENT = "内容为空",
    EXTERNAL_SOURCE = "该章节在站外，无法下载",
    ACCOUNT_CHANGED = "账号已切换，操作已取消",
    ACCOUNT_MISMATCH = "账号不一致，操作已取消",
    CANCELLED = "操作已取消",
    SUSPENDED = "设备进入休眠，操作已暂停",
    WORKER_FAILED = "后台任务出错，请重试",
    WORKER_NOT_RUNNING = "后台任务未启动，请重试",
    IPC_BACKPRESSURE = "后台任务繁忙，请稍后重试",
    BOOK_BUSY = "这本书已有进行中的下载任务",
    LIBRARY_CHANGED = "离线书库已变化，请重新发起下载",
    CATALOG_STALE = "目录已有更新，请刷新详情后再下载",
    WRITE_UNCERTAIN = "可能已发送成功，请刷新确认，避免重复提交",
    SYNC_UNVERIFIED = "网站进度未能确认，请稍后重试",
    POSITION_UNAVAILABLE = "无法定位到该位置，请从目录选择",
    READER_UNAVAILABLE = "阅读器暂不可用，请重试",
    INVALID_SELECTION = "请先选择章节",
    INTERNAL_ERROR = "出错了，请重试",
    WRITE_UNVERIFIED = "网站收藏写入尚未验证，暂不能在这里修改收藏",
    SESSION_INVALID = "登录信息无效，请重新登录",
    TOKEN_MISSING = "登录信息不完整，请重新登录",
    STORAGE_DURABILITY = "存储写入未能确认，请检查存储后重试",
    STORAGE_UNAVAILABLE = "存储不可用，请检查存储后重试",
    FILESYSTEM_UNAVAILABLE = "存储不可用，请检查存储后重试",
    CACHE_CORRUPT = "本地缓存校验失败，无法保存该内容",
    STORAGE_CORRUPT = "本地数据损坏，无法安全写入",
    UNSUPPORTED_FONT = "章节使用了无法处理的加密字体，暂时无法离线阅读",
    ASSET_FAILED = "插图下载失败，请稍后重试",
    INVALID_ASSET = "插图文件无效，章节未能保存",
    PASSWORD_REJECTED = "章节密码不正确",
    PASSWORD_UNLOCK_FAILED = "章节解锁失败，请重试",
    NO_LOCAL_PROGRESS = "本机还没有这本书的阅读进度",
    SERVER_ERROR = "网站暂时出错，请稍后重试",
    HTTP_ERROR = "网站请求失败，请稍后重试",
    REDIRECT_REJECTED = "网站跳转到了不受信任的地址，已拦截",
    TLS_UNAVAILABLE = "无法建立安全连接，请检查系统时间与网络",
    TLS_VERIFY_FAILED = "网站证书校验失败，已停止连接",
    UNSUPPORTED_PROXY = "不支持当前代理设置",
    UNSAFE_DOWNLOAD = "下载地址不安全，已拦截",
    UNSAFE_ASSET_URL = "插图地址不安全，章节未能保存",
    JSON_INVALID = "网站返回的数据无法识别",
    JSON_TOO_LARGE = "网站返回的数据过大",
    INVALID_QUERY = "请输入有效的搜索内容",
    INVALID_COMMENT = "评论内容无效，请修改后再发送",
    PUBLICATION_EXISTS = "离线文件已存在，请重试",
    UNKNOWN = "操作失败，请重试",
}

local DEFAULT = "操作失败，请重试"

-- Chinese text written for people: at least one CJK ideograph, at most a short ASCII word or
-- two ("EPUB"), no markup or long English. Protocol bodies and stack traces fail this test.
local function plain_chinese(text)
    if type(text) ~= "string" or text == "" or #text > 300 then return false end
    if text:find("[<>{}\\]") then return false end
    local _, letters = text:gsub("%a", "")
    if letters > 8 then return false end
    return text:find("[\228-\233][\128-\191][\128-\191]") ~= nil
end

-- Codes whose own message is written by this plugin for the user and is more specific than the
-- mapping. Messages of any other code may come from the website or a library and are not shown.
local KEEP_OWN = {INVALID_PATH = true, INVALID_SELECTION = true, NOT_FOUND = true, LIBRARY_CHANGED = true,
    CATALOG_STALE = true, STORAGE_WRITE = true, STORAGE_INVALID = true}

function M.text(err)
    if type(err) == "string" then return plain_chinese(err) and err or DEFAULT end
    if type(err) ~= "table" then return DEFAULT end
    local code = err.code
    local own = err.user_message or err.message
    if code and KEEP_OWN[code] and plain_chinese(own) then return own end
    if code and M.BY_CODE[code] then return M.BY_CODE[code] end
    -- Only plugin-authored messages without an error code (UI notices) pass through.
    if code == nil and plain_chinese(own) then return own end
    return DEFAULT
end

-- True for transient failures where the screen keeps its previous content and offers a retry.
function M.retryable(err)
    if type(err) ~= "table" then return false end
    if err.retryable ~= nil then return err.retryable == true end
    local c = err.code
    return c == "TIMEOUT" or c == "NETWORK_OFFLINE" or c == "RATE_LIMITED" or c == "STORAGE_BUSY" or c == "BUSY"
end

-- "离线快照 · 更新于 3 小时前": the age of cached data shown while offline.
function M.age(fetched_at, now)
    if type(fetched_at) ~= "number" then return nil end
    local seconds = (now or os.time()) - fetched_at
    if seconds < 0 then return nil end
    if seconds < 60 then return "刚刚" end
    if seconds < 3600 then return math.floor(seconds / 60) .. " 分钟前" end
    if seconds < 86400 then return math.floor(seconds / 3600) .. " 小时前" end
    return math.floor(seconds / 86400) .. " 天前"
end
function M.offline(fetched_at, now)
    local age = M.age(fetched_at, now)
    return age and ("离线快照 · 更新于 " .. age) or "离线快照"
end
return M
