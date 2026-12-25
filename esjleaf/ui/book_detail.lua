-- Book detail page. Data and callbacks are injected; this widget never fetches content, opens
-- accounts, or changes reading state. Portrait uses a single vertical flow; wide landscape splits
-- into left (cover + actions) and right (metadata, summary, newest chapters). The summary comes
-- first in the space that is left; the newest chapters take what it does not need.
local Button = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local LeftContainer = require("ui/widget/container/leftcontainer")
local OverlapGroup = require("ui/widget/overlapgroup")
local RightContainer = require("ui/widget/container/rightcontainer")
local TextBoxWidget = require("ui/widget/textboxwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local K = require("esjleaf.ui.kit")
local Scale = require("esjleaf.ui.scale")
local T = require("esjleaf.ui.tokens")
local Shell = require("esjleaf.ui.shell")

local function text(value, fallback)
    return type(value) == "string" and value ~= "" and value or fallback or ""
end
local function preview(value, max_bytes)
    if #value <= max_bytes then return value, false end
    local cut = max_bytes
    while cut > 0 and value:byte(cut + 1) and value:byte(cut + 1) >= 128 and value:byte(cut + 1) < 192 do
        cut = cut - 1
    end
    return value:sub(1, cut) .. "…", true
end
local function favorite_label(is_favorite, writable)
    if is_favorite == true then return "★ 已收藏" end
    if is_favorite == false then return writable and "☆ 收藏" or "未收藏" end
    return "收藏未知"
end

local Detail = Shell:extend{name="esjleaf_book_detail", back=true, no_pager=true, title="", flat_header=true}
function Detail:init()
    self.book = self.book or {}
    Shell.init(self)
end
function Detail:_action(label, width, height, callback)
    return Button:new{text=label, width=width, height=height, radius=0,
        margin=0, padding=0, bordersize=0,
        text_font_size=Scale.font(15), text_font_bold=false, show_parent=self,
        enabled=type(callback) == "function", callback=callback or function() end}
end
-- Text actions in one row with short dividers between them: {key, label, callback}.
function Detail:_actionRow(width, items)
    local h = K.px(T.HIT_MIN)
    local line_w = K.hairline()
    local w = math.floor((width - (#items - 1) * line_w) / #items)
    local row, focus = HorizontalGroup:new{align="center"}, {}
    for n, item in ipairs(items) do
        if n > 1 then row[#row+1] = K.rule(line_w, {h=K.px(20)}) end
        local button = self:_action(item[2], n == #items and width - (n - 1) * (w + line_w) or w, h, item[3])
        self[item[1]] = button
        row[#row+1] = button; focus[n] = button
    end
    return row, focus
end
function Detail:_chapterCount()
    local book = self.book
    local chapters = 0
    for _, entry in ipairs(type(book.entries) == "table" and book.entries or {}) do
        if entry.kind ~= "volume" then chapters = chapters + 1 end
    end
    if type(book.chapter_count) == "number" and book.chapter_count >= 0 and book.chapter_count < 10000000 then
        chapters = math.floor(book.chapter_count)
    end
    return chapters
end
-- Title, author, category and tags; the chapter counts end at `height` (the cover's lower edge).
-- `lines` caps the title; a single line also leaves out the tags (short windows).
function Detail:_metaGroup(meta_w, height, lines)
    local book = self.book
    local title = preview(text(book.title, "未命名作品"):gsub("[\r\n]+", " "), 4096)
    self.title_widget = K.box(title, {width=meta_w, size=22, bold=true, title=true, lines=lines})
    self.author_widget = K.text(preview(text(book.author, "作者未标注"), 512),
        {width=meta_w, size=T.FONT.small, color=K.MUTED})
    local cat = text(book.category or book.status)
    local facts = {}
    if cat ~= "" then facts[1] = cat end
    if book.updated_at then facts[#facts+1] = book.updated_at .. " 更新" end
    local tags = {}
    for i, tag in ipairs(type(book.tags) == "table" and book.tags or {}) do
        if i > 5 then break end
        local label = type(tag) == "table" and text(tag.name or tag.title) or text(tag)
        if label ~= "" and label ~= cat then tags[#tags+1] = label end
    end
    local stats_parts = {"共 " .. tostring(self:_chapterCount()) .. " 章"}
    local info = self.progress_info
    if info and info.chapter_index and info.chapter_total and info.chapter_total > info.chapter_index then
        stats_parts[2] = "还剩 " .. (info.chapter_total - info.chapter_index) .. " 章"
    end
    if type(self.downloaded_count) == "number" and self.downloaded_count > 0 then
        stats_parts[#stats_parts+1] = "已下载 " .. tostring(self.downloaded_count) .. " 章"
    end
    self.stats_widget = K.text(table.concat(stats_parts, "　"), {width=meta_w, size=T.FONT.meta})
    local meta = VerticalGroup:new{align="left", self.title_widget, K.vspace(K.px(6)), self.author_widget}
    if #facts > 0 then
        meta[#meta+1] = K.vspace(K.px(6))
        meta[#meta+1] = K.text(table.concat(facts, " · "), {width=meta_w, size=T.FONT.meta, color=K.MUTED})
    end
    self.tags_widget = #tags > 0 and lines > 1
        and K.box(preview(table.concat(tags, "　"), 768), {width=meta_w, size=T.FONT.meta, color=K.MUTED, lines=2})
        or nil
    if self.tags_widget then meta[#meta+1] = self.tags_widget end
    local free = (height or 0) - meta:getSize().h - self.stats_widget:getSize().h
    meta:resetLayout()
    meta[#meta+1] = K.vspace(math.max(K.px(6), free))
    meta[#meta+1] = self.stats_widget
    return meta
end
-- Honest local progress: only shown when a saved breakpoint exists.
function Detail:_readingProgress(width)
    local info = self.progress_info
    if not info or not info.label then return nil end
    local group = VerticalGroup:new{align="left"}
    self.progress_gauge_widget = nil
    if type(info.percent) == "number" then
        self.progress_gauge_widget = K.gauge(width, info.percent)
        local percent = K.text(math.floor(math.max(0, math.min(1, info.percent)) * 100 + 0.5) .. "%", {size=12, color=K.MUTED})
        local label = K.text(info.label, {width=width - percent:getSize().w - K.px(12), size=12, color=K.MUTED})
        local h = label:getSize().h
        group[1], group[2] = self.progress_gauge_widget, K.vspace(K.px(4))
        group[3] = OverlapGroup:new{dimen=Geom:new{w=width, h=h}, allow_mirroring=false, label,
            RightContainer:new{dimen=Geom:new{w=width, h=h}, percent}}
    else
        group[1] = K.text(info.label, {width=width, size=12, color=K.MUTED})
    end
    return group
end
-- The one solid action, then the text actions: one row in portrait, two in a narrow column.
function Detail:_actionBlock(width, two_rows)
    local gap = K.px(T.SPACE.s)
    self.read_button = K.primaryButton{text=self.read_label or "开始阅读", width=width, height=K.px(T.HIT_PRIMARY),
        enabled=type(self.on_read) == "function", show_parent=self, callback=self.on_read or function() end}
    local items = {{"catalog_button", "目录", self.on_catalog}, {"download_button", "下载", self.on_download},
        {"favorite_button", favorite_label(self.book.is_favorite, self.favorite_writable == true), self.on_favorite},
        {"comments_button", "评论", self.on_comments}, {"actions_button", "更多", self.on_actions}}
    local group = VerticalGroup:new{align="left", self.read_button, K.vspace(gap)}
    local focus = {{self.read_button}}
    self.website_button = nil
    if self.website_ahead then
        local hint = K.text("网站上读到 " .. (self.website_ahead.title or "") .. "，点此跳过去 ›", {size=13, width=width})
        self.website_button = K.tap(CenterContainer:new{dimen=Geom:new{w=width, h=K.px(36)}, hint},
            function() if not self.closed then self.website_ahead.callback() end end)
        group[#group+1] = self.website_button; focus[#focus+1] = {self.website_button}
    end
    if two_rows then
        group[#group+1], focus[#focus+1] = self:_actionRow(width, {items[1], items[2], items[3]})
        group[#group+1], focus[#focus+1] = self:_actionRow(width, {items[4], items[5]})
    else
        group[#group+1], focus[#focus+1] = self:_actionRow(width, items)
        group[#group+1] = K.vspace(gap)
        group[#group+1] = K.rule(width)
    end
    return group, focus
end
-- Heading with an optional link at the right margin; returns the row and the link's target.
function Detail:_blockHead(width, title, link, callback)
    local h = K.px(T.HIT_MIN)
    local row = OverlapGroup:new{dimen=Geom:new{w=width, h=h}, allow_mirroring=false,
        LeftContainer:new{dimen=Geom:new{w=width, h=h}, K.text(title, {size=T.FONT.body, bold=true})}}
    if not callback then return row end
    local label = K.text(link, {size=T.FONT.meta, color=K.MUTED})
    local tap = K.tap(RightContainer:new{dimen=Geom:new{w=label:getSize().w + K.px(24), h=h}, label},
        function() if not self.closed then callback() end end)
    row[2] = RightContainer:new{dimen=Geom:new{w=width, h=h}, tap}
    return row, tap
end
-- Chapters to offer: the next unread ones when the position is known, else the newest, newest first.
function Detail:_nextEntries(limit)
    local entries, out = type(self.book.entries) == "table" and self.book.entries or {}, {}
    if not self.on_chapter then return out, false end
    local passed = false
    for _, entry in ipairs(self.current_key and entries or {}) do
        if #out >= limit then break end
        if passed and entry.kind == "chapter" then out[#out+1] = entry end
        if entry.chapter_key == self.current_key then passed = true end
    end
    if #out > 0 then return out, true end
    for i = #entries, 1, -1 do
        if #out >= limit then break end
        if entries[i].kind == "chapter" then out[#out+1] = entries[i] end
    end
    return out, false
end
function Detail:_latestRow(entry, width)
    local h = K.px(T.HIT_MIN)
    local current = self.current_key ~= nil and entry.chapter_key == self.current_key
    local state = current and "读到这里" or self.downloaded_keys and self.downloaded_keys[entry.chapter_key] and "已下载"
    local row = OverlapGroup:new{dimen=Geom:new{w=width, h=h}, allow_mirroring=false}
    local state_w = 0
    if state then
        local label = K.text(state, {size=12, color=current and K.BLACK or K.MUTED})
        state_w = label:getSize().w + K.px(12)
        row[1] = RightContainer:new{dimen=Geom:new{w=width, h=h}, label}
    end
    row[#row+1] = LeftContainer:new{dimen=Geom:new{w=width, h=h},
        K.text(text(entry.title, "未命名章节"), {size=16, bold=current, width=width - state_w})}
    row[#row+1] = K.rule(width)
    local cell = K.tap(row, function() if not self.closed then self.on_chapter(entry) end end)
    cell.entry = entry
    return cell
end
local LATEST_MAX, SUMMARY_MIN = 5, 3
-- The summary preview and how it breaks at `width`. Only one line is drawn for the measurement.
function Detail:_measureSummary(width)
    local summary, was_cut = preview(text(self.book.summary, "暂无简介。"), 6000)
    -- Blank lines between paragraphs would waste the preview's few lines; the full text keeps them.
    summary = summary:gsub("\r", ""):gsub("\n%s*\n", "\n")
    local m = {was_cut = was_cut}
    function m.box(height)
        return TextBoxWidget:new{text=summary, face=K.face(T.FONT.body), width=width, height=height,
            height_adjust=false, height_overflow_show_ellipsis=true, alignment="left", line_height=0.3, fgcolor=K.BLACK}
    end
    local sample = m.box(1)
    m.line_h, m.total = sample:getLineHeight(), math.max(1, sample:getAllLineCount())
    -- The box is a few pixels taller than its lines, for descenders of the last one.
    m.tail = math.max(0, sample:getSize().h - m.line_h)
    sample:free()
    return m
end
-- Height below which the lower part loses the summary's minimum lines or the newest chapter.
function Detail:_lowerMin(m)
    local h = K.px(T.HIT_MIN) + math.min(m.total, SUMMARY_MIN) * m.line_h + m.tail
    if #self:_nextEntries(1) > 0 then h = h + K.px(T.SPACE.s) + 2 * K.px(T.HIT_MIN) end
    return h
end
-- Summary and newest chapters in `avail_h`; appends their focus rows to `focus`.
function Detail:_lowerBlock(width, avail_h, focus, m)
    local head_h, gap, row_h = K.px(T.HIT_MIN), K.px(T.SPACE.s), K.px(T.HIT_MIN)
    local line_h, total = m.line_h, m.total
    local room = avail_h - head_h - m.tail
    local latest, unread = self:_nextEntries(LATEST_MAX)
    local shown, lines = 0, nil
    -- In a book being read the chapters take the room beyond the summary's minimum.
    for count = unread and #latest or math.min(3, #latest), 1, -1 do
        local left = room - gap - head_h - count * row_h
        if left >= math.min(total, SUMMARY_MIN) * line_h then
            shown = count
            lines = math.min(total, math.floor(left / line_h))
            shown = shown + math.min(#latest - shown, math.floor((left - lines * line_h) / row_h))
            break
        end
    end
    lines = lines or math.max(1, math.min(total, math.floor(room / line_h)))
    self.summary_widget = m.box(lines * line_h)
    self.summary_truncated = m.was_cut or lines < total
    local head, link = self:_blockHead(width, "简介", "展开 ›", self.summary_truncated and self.on_summary or nil)
    self.summary_button = link
    local group = VerticalGroup:new{align="left"}
    local function add_summary()
        if link then focus[#focus+1] = {link} end
        group[#group+1] = head; group[#group+1] = self.summary_widget
    end
    -- A book in progress: the next chapters come first; otherwise what the book is about.
    if not unread or shown == 0 then add_summary() end
    self.latest_cells = {}
    if shown > 0 then
        local latest_head, all = self:_blockHead(width, unread and "还没读的" or "最新章节", "全部 " .. self:_chapterCount() .. " 章 ›", self.on_catalog)
        if not unread then group[#group+1] = K.vspace(gap) end
        group[#group+1] = latest_head
        if all then focus[#focus+1] = {all} end
        for i = 1, shown do
            local cell = self:_latestRow(latest[i], width)
            self.latest_cells[i] = cell
            group[#group+1] = cell; focus[#focus+1] = {cell}
        end
        if unread then group[#group+1] = K.vspace(gap); add_summary() end
    end
    return group
end
function Detail:_coverWidget(cover_w, cover_h)
    local cover = K.cover{path=self.cover_path, book_id=self.book.book_id, title=self.book.title,
        author=self.book.author, category=self.book.category, width=cover_w, height=cover_h}
    self.cover_slot = cover
    self.cover_widget = K.tap(cover, self.on_cover, nil, {focus_border=true})
    return self.cover_widget
end
function Detail:_addFocus(rows)
    if self.on_cover then self.layout[#self.layout+1] = {self.cover_widget} end
    for _, row in ipairs(rows) do self.layout[#self.layout+1] = row end
end
function Detail:_renderWide(width, height)
    local margin = K.px(T.MARGIN)
    local gap = K.px(T.SPACE.xl)
    local inner = width - 2 * margin
    local left_w = math.floor((inner - gap) * 0.4)
    local right_w = inner - left_w - gap
    local pad = K.px(T.SPACE.s)
    local border = K.FOCUS_BORDER()
    local actions, focus = self:_actionBlock(left_w, true)
    local progress = self:_readingProgress(left_w)
    local left_fixed = 2 * pad + 2 * border + actions:getSize().h + K.px(T.SPACE.m)
        + (progress and (progress:getSize().h + K.px(T.SPACE.m)) or 0)
    local cover_h = math.floor(math.min(K.px(300), left_w * 0.9 * 1.5, math.max(K.px(84), height - left_fixed)))
    local left = VerticalGroup:new{align="center", self:_coverWidget(math.floor(cover_h / 1.5), cover_h), K.vspace(K.px(T.SPACE.m))}
    if progress then left[#left+1] = progress; left[#left+1] = K.vspace(K.px(T.SPACE.m)) end
    left[#left+1] = actions

    local meta = self:_metaGroup(right_w, nil, 3)
    local right = VerticalGroup:new{align="left", meta, K.vspace(K.px(T.SPACE.s)), K.rule(right_w)}
    right[4] = self:_lowerBlock(right_w, height - 2 * pad - right:getSize().h, focus,
        self:_measureSummary(right_w))
    right:resetLayout()
    self:_addFocus(focus)
    return FrameContainer:new{width=width, height=height, padding=0, padding_left=margin, padding_top=pad,
        margin=0, bordersize=0, HorizontalGroup:new{align="top", left, K.hspace(gap), right}}
end
function Detail:renderBody(width, height)
    if width >= height and width >= K.px(680) then return self:_renderWide(width, height) end
    local margin, border = K.px(T.MARGIN), K.FOCUS_BORDER()
    local inner = width - 2 * margin
    local gap, pad = K.px(T.SPACE.l), K.px(T.SPACE.s)
    local actions, focus = self:_actionBlock(inner, false)
    local progress = self:_readingProgress(inner)
    local summary = self:_measureSummary(inner)
    -- Everything between the page head and the lower part, except the cover itself.
    local fixed = 2 * border + K.px(T.SPACE.m) + actions:getSize().h + pad
        + (progress and (progress:getSize().h + K.px(T.SPACE.m)) or 0)
    local budget = height - fixed - self:_lowerMin(summary)
    local cover_h = math.floor(math.min(K.px(228), inner * 0.3 * 1.5, math.max(K.px(84), budget)))
    local cover_w = math.floor(cover_h / 1.5)
    local meta
    for lines = 3, 1, -1 do
        meta = self:_metaGroup(inner - cover_w - border - gap, cover_h, lines)
        if lines == 1 or meta:getSize().h <= math.max(cover_h, budget) then break end
        meta:free()
    end
    local hero = HorizontalGroup:new{align="top", self:_coverWidget(cover_w, cover_h), K.hspace(gap - border),
        VerticalGroup:new{align="left", K.vspace(border), meta}}
    -- The cover's reserved focus outline hangs into the margin, so the image starts at it.
    local body = VerticalGroup:new{align="left",
        FrameContainer:new{padding=0, padding_left=margin - border, margin=0, bordersize=0, hero}, K.vspace(K.px(T.SPACE.m))}
    local column = VerticalGroup:new{align="left"}
    if progress then column[1] = progress; column[2] = K.vspace(K.px(T.SPACE.m)) end
    column[#column+1] = actions
    column[#column+1] = K.vspace(pad)
    local used = body:getSize().h + column:getSize().h
    column[#column+1] = self:_lowerBlock(inner, height - used, focus, summary)
    column:resetLayout(); body:resetLayout()
    body[#body+1] = FrameContainer:new{padding=0, padding_left=margin, margin=0, bordersize=0, column}
    self:_addFocus(focus)
    return FrameContainer:new{width=width, height=height, padding=0, margin=0, bordersize=0, body}
end
-- Update the favorite button in place without rebuilding the page (UX_SPEC §3.5).
function Detail:setFavorite(is_favorite, writable)
    self.book.is_favorite = is_favorite
    if writable ~= nil then self.favorite_writable = writable == true end
    local btn = self.favorite_button
    if self.closed or not btn then return end
    btn:setText(favorite_label(is_favorite, self.favorite_writable == true), btn.width)
    if btn.dimen and btn.dimen.x and btn.dimen.y then
        UIManager:setDirty(self, "ui", Geom:new{x=btn.dimen.x, y=btn.dimen.y, w=btn.dimen.w, h=btn.dimen.h})
    else
        UIManager:setDirty(self, "ui")
    end
end
function Detail:setCover(path)
    -- An unchanged token is redrawn only while the slot still shows the jacket.
    if self.closed or (path == self.cover_path and (not path or (self.cover_slot and self.cover_slot:isLoaded()))) then return end
    self.cover_path = path
    -- Only the fixed-size cover slot changes: swap its image and repaint that rectangle.
    local slot = self.cover_slot
    if slot and slot.setCoverPath and slot.dimen and slot.dimen.x then
        if slot:setCoverPath(path) then
            self.dithered = self:_showsImages()
            UIManager:setDirty(self, "ui", slot.dimen, slot:isLoaded())
        end
        return
    end
    self:refreshBody()
end
-- Rotation repacks portrait/landscape in place instead of closing the detail page (UX_SPEC §1.3).
function Detail:onShowingReader()
    Shell.onShowingReader(self)
    self:close()
end
Detail.onSetupShowReader = Detail.onShowingReader
function Detail:onShow() Shell.onShow(self) end
-- Registers the detail's cover queue again (e.g. after covers were switched back on).
function Detail:queueCovers()
    if self.on_load_covers and not self.closed then self.on_load_covers() end
end
return Detail
