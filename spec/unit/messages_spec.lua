return function(t)
    local Messages = require("esjleaf.ui.messages")
    local Tokens = require("esjleaf.ui.tokens")

    t.test("Error codes map to Simplified Chinese; raw protocol text never reaches the screen", function()
        t.eq(Messages.text({code = "TIMEOUT", message = "socket timeout after 30s"}), "连接超时，请检查网络后重试")
        t.eq(Messages.text({code = "AUTH_REQUIRED", message = "登入已失效"}), "登录已失效，请重新登录")
        -- Unknown code with English or markup: generic text.
        t.eq(Messages.text({code = "SOMETHING", message = "HTTP 502 Bad Gateway <html>"}), "操作失败，请重试")
        -- Unknown codes never show their message (it may come from the website).
        t.eq(Messages.text({code = "SOMETHING", message = "網站拒絕"}), "操作失败，请重试")
        t.eq(Messages.text({code = "COMMENT_REJECTED", message = "伺服器訊息"}), "评论未能发送，网站拒绝了这条评论")
        -- Plugin notices without a code pass through.
        t.eq(Messages.text({message = "暂无可下载章节"}), "暂无可下载章节")
        -- Mapped codes that carry a more specific user message keep it (short ASCII words allowed).
        t.eq(Messages.text({code = "STORAGE_WRITE", message = "目录已更新，但部分旧 EPUB 文件未能删除"}),
            "目录已更新，但部分旧 EPUB 文件未能删除")
        t.eq(Messages.text(nil), "操作失败，请重试")
        t.eq(Messages.text({code = "WRITE_UNVERIFIED", message = "favorite write unverified"}),
            "网站收藏写入尚未验证，暂不能在这里修改收藏")
        -- Every user-reachable code has its own Simplified Chinese text (never the generic one).
        for _, code in ipairs({"UNSUPPORTED_FONT", "ASSET_FAILED", "INVALID_ASSET", "STORAGE_CORRUPT", "CACHE_CORRUPT",
            "UNSAFE_ASSET_URL", "SESSION_INVALID", "STORAGE_DURABILITY", "AUTH_REJECTED", "COMMENT_REJECTED"}) do
            local text = Messages.text({code = code, message = "raw server text"})
            t.ok(text ~= "操作失败，请重试" and not text:find("raw"), code .. " has no dedicated message")
        end
        t.eq(Messages.text("stack traceback: x.lua:1"), "操作失败，请重试")
        t.ok(Messages.retryable({code = "TIMEOUT"}) and not Messages.retryable({code = "NOT_FOUND"}))
        t.ok(Messages.retryable({code = "NOT_FOUND", retryable = true}))
    end)

    t.test("Grid columns follow physical width: PW 3/4, Scribe 5/6, small 3", function()
        local function screen(w, dpi, h)
            return {getWidth = function() return w end, getHeight = function() return h end, getDPI = function() return dpi end}
        end
        t.eq(Tokens.gridColumns(screen(600, 167)), 3)
        t.eq(Tokens.gridColumns(screen(1264, 300)), 3)
        t.eq(Tokens.gridColumns(screen(1680, 300)), 4)
        t.eq(Tokens.gridColumns(screen(1986, 300)), 5)
        t.eq(Tokens.gridColumns(screen(2648, 300)), 6)
        for _, c in ipairs({{600, 167, 2, 800}, {1264, 300, 2, 1680}, {1680, 300, 3, 1264}, {1986, 300, 2, 2648}, {2648, 300, 4, 1986}}) do
            t.eq(Tokens.cardColumns(screen(c[1], c[2], c[4])), c[3])
        end
    end)
end
