-- Book detail page. Data and callbacks are injected; this widget never
-- fetches content, opens accounts, or changes reading state.
local Button = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local LineWidget = require("ui/widget/linewidget")
local TextBoxWidget = require("ui/widget/textboxwidget")
local VerticalGroup = require("ui/widget/verticalgroup")
local K = require("esjzone.ui.kit")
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

local Detail = Shell:extend{name="esjzone_book_detail", back=true, no_pager=true, title="作品详情"}
function Detail:init()
    self.book = self.book or {}
    Shell.init(self)
end
function Detail:_action(label, width, height, callback, primary)
    return Button:new{text=label, width=width, height=height, radius=primary and math.floor(height / 2) or K.px(6),
        margin=0, padding_h=K.px(6), padding_v=0, bordersize=primary and K.px(2) or K.px(1),
        text_font_size=primary and 18 or 16, text_font_bold=primary == true, show_parent=self,
        enabled=type(callback) == "function", callback=callback or function() end}
end
function Detail:_stat(value, label, width)
    return CenterContainer:new{dimen=Geom:new{w=width, h=K.px(54)}, VerticalGroup:new{align="center",
        K.text(value, {size=18, bold=true, width=width - K.px(8)}),
        K.text(label, {size=12, color=K.MUTED})}}
end
function Detail:renderBody(width, height)
    local book = self.book
    local margin = K.px(20)
    local inner = width - 2 * margin
    local gap = K.px(18)
    local cover_w = math.floor(math.min(K.px(150), inner * 0.32))
    local cover_h = math.floor(cover_w * 1.45)
    local meta_w = inner - cover_w - gap
    local title = preview(text(book.title, "未命名作品"):gsub("[\r\n]+", " "), 4096)
    self.title_widget = K.box(title, {width=meta_w, size=22, bold=true, lines=4})
    local byline = preview(text(book.author, "作者未标注"), 512) .. (book.updated_at and ("  ·  " .. book.updated_at .. " 更新") or "")
    self.author_widget = K.text(byline, {width=meta_w, size=15, color=K.MUTED})
    local tags = {}
    for i, tag in ipairs(type(book.tags) == "table" and book.tags or {}) do
        if i > 6 then break end
        local label = type(tag) == "table" and text(tag.name or tag.title) or text(tag)
        if label ~= "" then tags[#tags+1] = label end
    end
    self.tags_widget = K.box(preview(table.concat(tags, " · "), 768), {width=meta_w, size=13, color=K.MUTED, lines=2})
    local meta = VerticalGroup:new{align="left", self.title_widget, K.vspace(K.px(8)), self.author_widget,
        K.vspace(K.px(8)), self.tags_widget}
    local cover = K.cover{path=self.cover_path, title=book.title, width=cover_w, height=cover_h}
    self.cover_slot = cover
    self.cover_widget = K.tap(cover, self.on_cover)
    local hero = HorizontalGroup:new{align="top", self.cover_widget, K.hspace(gap), meta}

    local chapters = 0
    for _, entry in ipairs(type(book.entries) == "table" and book.entries or {}) do
        if entry.kind ~= "volume" then chapters = chapters + 1 end
    end
    if type(book.chapter_count) == "number" and book.chapter_count >= 0 and book.chapter_count < 10000000 then
        chapters = math.floor(book.chapter_count)
    end
    local third = math.floor(inner / 3)
    local function divider() return LineWidget:new{dimen=Geom:new{w=K.px(1), h=K.px(34)}, background=K.RULE} end
    local stats = HorizontalGroup:new{align="center",
        self:_stat(tostring(chapters), "章节", third - 1), divider(),
        self:_stat(text(book.category or book.status, "—"), "类型", third - 1), divider(),
        self:_stat(book.is_favorite == true and "已收藏" or book.is_favorite == false and "未收藏" or "—", "收藏",
            inner - 2 * third)}

    local button_h, button_gap = K.px(48), K.px(10)
    self.read_button = self:_action(self.read_label or "开始阅读", inner, button_h, self.on_read, true)
    local small_w = math.floor((inner - 3 * button_gap) / 4)
    self.catalog_button = self:_action("目录", small_w, K.px(42), self.on_catalog)
    self.download_button = self:_action("下载", small_w, K.px(42), self.on_download)
    self.comments_button = self:_action("评论", small_w, K.px(42), self.on_comments)
    self.actions_button = self:_action("更多", inner - 3 * small_w - 3 * button_gap, K.px(42), self.on_actions)
    local actions = VerticalGroup:new{align="left", self.read_button, K.vspace(button_gap),
        HorizontalGroup:new{self.catalog_button, K.hspace(button_gap), self.download_button,
            K.hspace(button_gap), self.comments_button, K.hspace(button_gap), self.actions_button}}

    local heading = K.text("简介", {size=17, bold=true})
    local link_h = K.px(34)
    local fixed = K.px(14) + hero:getSize().h + K.px(16) + K.px(54) + K.px(16) + actions:getSize().h
        + K.px(20) + heading:getSize().h + K.px(8) + link_h + K.px(8)
    local face = K.face(16)
    local line_h = math.floor(face.size * 1.3 + 0.5)
    local summary_h = math.max(line_h, math.floor((height - fixed) / line_h) * line_h)
    local summary, was_cut = preview(text(book.summary, "暂无简介。"), 6000)
    self.summary_widget = TextBoxWidget:new{text=summary, face=face, width=inner, height=summary_h,
        height_adjust=false, height_overflow_show_ellipsis=true, alignment="left", line_height=0.3, fgcolor=K.BLACK}
    self.summary_truncated = was_cut or self.summary_widget.line_with_ellipsis ~= nil
    local link
    if self.summary_truncated and self.on_summary then
        self.summary_button = Button:new{text="展开完整简介 ›", width=inner, height=link_h, bordersize=0, radius=0,
            text_font_size=14, text_font_bold=false, show_parent=self, callback=self.on_summary}
        link = self.summary_button
    else self.summary_button = nil; link = K.vspace(link_h) end

    local body = VerticalGroup:new{align="left", K.vspace(K.px(14)), hero, K.vspace(K.px(16)),
        K.rule(inner), stats, K.rule(inner), K.vspace(K.px(16)), actions, K.vspace(K.px(20)),
        heading, K.vspace(K.px(8)), self.summary_widget, link}
    if self.on_cover then self.layout[#self.layout+1] = {self.cover_widget} end
    self.layout[#self.layout+1] = {self.read_button}
    self.layout[#self.layout+1] = {self.catalog_button, self.download_button, self.comments_button, self.actions_button}
    if self.summary_button then self.layout[#self.layout+1] = {self.summary_button} end
    return FrameContainer:new{width=width, height=height, padding=0, padding_left=margin, margin=0, bordersize=0, body}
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
            require("ui/uimanager"):setDirty(self, "ui", slot.dimen, slot:isLoaded())
        end
        return
    end
    self:refreshBody()
end
-- Close a stale geometry instead of leaving an inaccessible overlay on rotate.
function Detail:onScreenResize() self:close(); return true end
function Detail:onSetRotationMode(rotation)
    if rotation ~= nil and rotation ~= require("device").screen:getRotationMode() then self:close() end
    return false
end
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
