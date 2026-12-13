-- Book detail page (UX_SPEC §3.5). Data and callbacks are injected; this widget never
-- fetches content, opens accounts, or changes reading state.
-- Portrait uses a single vertical flow; wide landscape splits into left (cover + actions)
-- and right (metadata + summary) so controls stay inside the viewport on every Kindle size.
local Button = require("ui/widget/button")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local LeftContainer = require("ui/widget/container/leftcontainer")
local OverlapGroup = require("ui/widget/overlapgroup")
local ProgressWidget = require("ui/widget/progresswidget")
local RightContainer = require("ui/widget/container/rightcontainer")
local TextBoxWidget = require("ui/widget/textboxwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local K = require("esjzone.ui.kit")
local T = require("esjzone.ui.tokens")
local Shell = require("esjzone.ui.shell")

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

local Detail = Shell:extend{name="esjzone_book_detail", back=true, no_pager=true, title="作品详情"}
function Detail:init()
    self.book = self.book or {}
    Shell.init(self)
end
function Detail:_action(label, width, height, callback)
    return Button:new{text=label, width=width, height=height, radius=K.px(6),
        margin=0, padding_h=K.px(4), padding_v=0, bordersize=K.px(1),
        text_font_size=T.FONT.small, text_font_bold=false, show_parent=self,
        enabled=type(callback) == "function", callback=callback or function() end}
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
function Detail:_metaGroup(meta_w, title_lines)
    local book = self.book
    local title = preview(text(book.title, "未命名作品"):gsub("[\r\n]+", " "), 4096)
    self.title_widget = K.box(title, {width=meta_w, size=22, bold=true, title=true, lines=title_lines or 3})
    local byline = preview(text(book.author, "作者未标注"), 512)
        .. (book.updated_at and (" · " .. book.updated_at .. " 更新") or "")
    self.author_widget = K.text(byline, {width=meta_w, size=T.FONT.small, color=K.MUTED})
    local tags = {}
    local cat = text(book.category or book.status)
    if cat ~= "" then tags[1] = cat end
    for i, tag in ipairs(type(book.tags) == "table" and book.tags or {}) do
        if i > 5 then break end
        local label = type(tag) == "table" and text(tag.name or tag.title) or text(tag)
        if label ~= "" and label ~= cat then tags[#tags+1] = label end
    end
    self.tags_widget = #tags > 0
        and K.box(preview(table.concat(tags, " · "), 768), {width=meta_w, size=T.FONT.meta, color=K.MUTED, lines=2})
        or nil
    local stats_parts = {tostring(self:_chapterCount()) .. " 章"}
    if type(self.downloaded_count) == "number" and self.downloaded_count > 0 then
        stats_parts[#stats_parts+1] = "已下载 " .. tostring(self.downloaded_count) .. " 章"
    end
    self.stats_widget = K.text(table.concat(stats_parts, " · "), {width=meta_w, size=T.FONT.meta, color=K.MUTED})
    local meta = VerticalGroup:new{align="left", self.title_widget, K.vspace(K.px(6)), self.author_widget}
    if self.tags_widget then meta[#meta+1] = K.vspace(K.px(4)); meta[#meta+1] = self.tags_widget end
    meta[#meta+1] = K.vspace(K.px(4)); meta[#meta+1] = self.stats_widget
    return meta
end
-- Honest local progress strip: only shown when a saved breakpoint exists.
function Detail:_readingProgress(width)
    local info = self.progress_info
    if not info or not info.label then return nil end
    local label = K.text(info.label, {width=width, size=T.FONT.meta, color=K.MUTED})
    local group = VerticalGroup:new{align="left", label}
    if type(info.percent) == "number" then
        local pct = math.max(0, math.min(1, info.percent))
        group[#group+1] = K.vspace(K.px(4))
        group[#group+1] = ProgressWidget:new{width=width, height=K.px(8), percentage=pct,
            bordersize=K.px(1), margin_v=K.px(1), margin_h=K.px(1), radius=0,
            bordercolor=K.BLACK, bgcolor=K.WHITE, fillcolor=K.BLACK}
    end
    return group
end
-- Primary CTA (solid black) + 5 high-frequency secondary buttons (single row in portrait,
-- two rows in a narrow landscape column).
function Detail:_actionBlock(width, two_rows)
    local gap = K.px(T.SPACE.s)
    local primary_h = K.px(T.HIT_PRIMARY)
    local secondary_h = K.px(T.HIT_MIN)
    self.read_button = K.primaryButton{text=self.read_label or "开始阅读", width=width, height=primary_h,
        enabled=type(self.on_read) == "function", show_parent=self, callback=self.on_read or function() end}
    local fav_text = favorite_label(self.book.is_favorite, self.favorite_writable == true)
    if two_rows then
        local w3 = math.floor((width - 2 * gap) / 3)
        local w2 = math.floor((width - gap) / 2)
        self.catalog_button = self:_action("目录", w3, secondary_h, self.on_catalog)
        self.download_button = self:_action("下载", w3, secondary_h, self.on_download)
        self.favorite_button = self:_action(fav_text, width - 2 * w3 - 2 * gap, secondary_h, self.on_favorite)
        self.comments_button = self:_action("评论", w2, secondary_h, self.on_comments)
        self.actions_button = self:_action("更多", width - w2 - gap, secondary_h, self.on_actions)
        local row1 = HorizontalGroup:new{self.catalog_button, K.hspace(gap), self.download_button,
            K.hspace(gap), self.favorite_button}
        local row2 = HorizontalGroup:new{self.comments_button, K.hspace(gap), self.actions_button}
        return VerticalGroup:new{align="left", self.read_button, K.vspace(gap), row1, K.vspace(gap), row2},
            {{self.read_button}, {self.catalog_button, self.download_button, self.favorite_button},
                {self.comments_button, self.actions_button}}
    end
    local small_w = math.floor((width - 4 * gap) / 5)
    self.catalog_button = self:_action("目录", small_w, secondary_h, self.on_catalog)
    self.download_button = self:_action("下载", small_w, secondary_h, self.on_download)
    self.favorite_button = self:_action(fav_text, small_w, secondary_h, self.on_favorite)
    self.comments_button = self:_action("评论", small_w, secondary_h, self.on_comments)
    self.actions_button = self:_action("更多", width - 4 * small_w - 4 * gap, secondary_h, self.on_actions)
    local row = HorizontalGroup:new{self.catalog_button, K.hspace(gap), self.download_button, K.hspace(gap),
        self.favorite_button, K.hspace(gap), self.comments_button, K.hspace(gap), self.actions_button}
    return VerticalGroup:new{align="left", self.read_button, K.vspace(gap), row},
        {{self.read_button}, {self.catalog_button, self.download_button, self.favorite_button,
            self.comments_button, self.actions_button}}
end
-- Summary section filling exactly `avail_h`: heading + optional "展开全文 ›" share one row so
-- tall action areas on short screens never push the link outside the viewport.
function Detail:_summaryBlock(width, avail_h)
    local head_h = K.px(T.HIT_MIN)
    local gap = K.px(T.SPACE.xs)
    local face = K.face(T.FONT.body)
    local line_h = math.max(1, math.floor(face.size * 1.3 + 0.5))
    local text_budget = math.max(line_h, avail_h - head_h - gap)
    local summary_h = math.max(line_h, math.floor(text_budget / line_h) * line_h)
    local summary, was_cut = preview(text(self.book.summary, "暂无简介。"), 6000)
    self.summary_widget = TextBoxWidget:new{text=summary, face=face, width=width, height=summary_h,
        height_adjust=false, height_overflow_show_ellipsis=true, alignment="left", line_height=0.3, fgcolor=K.BLACK}
    self.summary_truncated = was_cut or self.summary_widget.line_with_ellipsis ~= nil
    local head_row = OverlapGroup:new{dimen=Geom:new{w=width, h=head_h}, allow_mirroring=false,
        LeftContainer:new{dimen=Geom:new{w=width, h=head_h}, K.text("简介", {size=T.FONT.body, bold=true})}}
    if self.summary_truncated and self.on_summary then
        local link_w = math.min(math.floor(width * 0.5), K.px(132))
        self.summary_button = Button:new{text="展开全文 ›", width=link_w, height=head_h, bordersize=0, radius=0,
            padding=0, margin=0, text_font_size=T.FONT.meta, text_font_bold=false, show_parent=self,
            callback=self.on_summary}
        head_row[#head_row+1] = RightContainer:new{dimen=Geom:new{w=width, h=head_h}, self.summary_button}
    else
        self.summary_button = nil
    end
    return VerticalGroup:new{align="left", head_row, K.vspace(gap), self.summary_widget}
end
function Detail:_coverWidget(cover_w, cover_h)
    local cover = K.cover{path=self.cover_path, book_id=self.book.book_id, title=self.book.title,
        author=self.book.author, category=self.book.category, width=cover_w, height=cover_h}
    self.cover_slot = cover
    self.cover_widget = K.tap(cover, self.on_cover, nil, {focus_border=true})
    return self.cover_widget
end
function Detail:_renderWide(width, height)
    local margin = K.px(T.MARGIN)
    local gap = K.px(T.SPACE.l)
    local inner = width - 2 * margin
    local left_w = math.floor((inner - gap) * 0.42)
    local right_w = math.min(K.px(640), inner - left_w - gap)
    local pad_v = K.px(T.SPACE.m)
    local actions, action_focus = self:_actionBlock(left_w, true)
    local progress = self:_readingProgress(left_w)
    local left_fixed = pad_v * 2 + actions:getSize().h + K.px(T.SPACE.m)
        + (progress and (progress:getSize().h + K.px(T.SPACE.s)) or 0)
    local max_cover_h = math.max(K.px(84), height - left_fixed)
    local cover_h = math.min(max_cover_h, math.floor(math.min(K.px(210), left_w * 0.72) * 1.45))
    local cover_w = math.max(K.px(58), math.floor(cover_h / 1.45))
    local cover_tap = self:_coverWidget(cover_w, cover_h)
    local left = VerticalGroup:new{align="center", cover_tap, K.vspace(K.px(T.SPACE.m))}
    if progress then left[#left+1] = progress; left[#left+1] = K.vspace(K.px(T.SPACE.s)) end
    left[#left+1] = actions

    local meta = self:_metaGroup(right_w, 3)
    local right_used = pad_v * 2 + meta:getSize().h + K.px(T.SPACE.s) + K.px(1) + K.px(T.SPACE.s)
    local summary = self:_summaryBlock(right_w, math.max(K.px(80), height - right_used))
    local right = VerticalGroup:new{align="left", meta, K.vspace(K.px(T.SPACE.s)), K.rule(right_w),
        K.vspace(K.px(T.SPACE.s)), summary}

    if self.on_cover then self.layout[#self.layout+1] = {self.cover_widget} end
    for _, row in ipairs(action_focus) do self.layout[#self.layout+1] = row end
    if self.summary_button then self.layout[#self.layout+1] = {self.summary_button} end

    local cols = HorizontalGroup:new{align="top", left, K.hspace(gap), right}
    return FrameContainer:new{width=width, height=height, padding=0, padding_left=margin, padding_top=pad_v,
        margin=0, bordersize=0, cols}
end
function Detail:renderBody(width, height)
    if width >= height and width >= K.px(680) then return self:_renderWide(width, height) end
    local margin = K.px(T.MARGIN)
    local inner = width - 2 * margin
    local gap = K.px(T.SPACE.m)
    local pad_top = K.px(T.SPACE.m)
    local pad_bot = K.px(T.SPACE.s)
    local actions, action_focus = self:_actionBlock(inner, false)
    local progress = self:_readingProgress(inner)
    local min_summary = K.px(T.HIT_MIN) + K.px(T.SPACE.xs) + math.floor(K.face(T.FONT.body).size * 1.3 + 0.5)
    local non_hero = pad_top + pad_bot + K.px(T.SPACE.m) + actions:getSize().h + K.px(T.SPACE.m)
        + (progress and (progress:getSize().h + K.px(T.SPACE.s)) or 0) + min_summary
    local max_cover_h = math.max(K.px(84), math.min(math.floor(height * 0.28), height - non_hero))
    local cover_w = math.floor(math.min(K.px(148), inner * 0.30, max_cover_h / 1.45))
    local cover_h = math.floor(cover_w * 1.45)
    local border = K.FOCUS_BORDER()
    local meta_w = math.max(K.px(120), inner - cover_w - 2 * border - gap)
    local meta = self:_metaGroup(meta_w, 3)
    local cover_tap = self:_coverWidget(cover_w, cover_h)
    local hero = HorizontalGroup:new{align="top", cover_tap, K.hspace(gap), meta}

    local used = pad_top + hero:getSize().h + K.px(T.SPACE.m) + actions:getSize().h + K.px(T.SPACE.m) + pad_bot
        + (progress and (progress:getSize().h + K.px(T.SPACE.s)) or 0)
    local summary = self:_summaryBlock(inner, math.max(min_summary, height - used))

    local body = VerticalGroup:new{align="left", K.vspace(pad_top), hero, K.vspace(K.px(T.SPACE.m))}
    if progress then body[#body+1] = progress; body[#body+1] = K.vspace(K.px(T.SPACE.s)) end
    body[#body+1] = actions
    body[#body+1] = K.vspace(K.px(T.SPACE.m))
    body[#body+1] = summary

    if self.on_cover then self.layout[#self.layout+1] = {self.cover_widget} end
    for _, row in ipairs(action_focus) do self.layout[#self.layout+1] = row end
    if self.summary_button then self.layout[#self.layout+1] = {self.summary_button} end
    return FrameContainer:new{width=width, height=height, padding=0, padding_left=margin, margin=0, bordersize=0, body}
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
