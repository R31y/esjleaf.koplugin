-- Pure rules for tiered EPUB packaging, volume grouping, capacity slicing, and chapter resolution.
-- Kept free of SQLite/KOReader so every edge case is unit-testable directly.
local Hash = require("esjzone.infra.hash")
local Packaging = {}

local MIB = 1024 * 1024

-- Device-tier single-EPUB budgets to keep CREngine memory bounded on 512 MiB vs 1 GiB Kindles.
Packaging.PW_LIMITS = {
    max_chapters = 128,
    max_xhtml_bytes = 16 * MIB,
    max_asset_bytes = 32 * MIB,
}

Packaging.SCRIBE_LIMITS = {
    max_chapters = 256,
    max_xhtml_bytes = 32 * MIB,
    max_asset_bytes = 64 * MIB,
}

function Packaging.limits(mem_mib)
    local src = (type(mem_mib) == "number" and mem_mib >= 768) and Packaging.SCRIBE_LIMITS or Packaging.PW_LIMITS
    return {
        max_chapters = src.max_chapters,
        max_xhtml_bytes = src.max_xhtml_bytes,
        max_asset_bytes = src.max_asset_bytes,
    }
end

-- Group catalog entries (ignoring kind == "volume" headings) in catalog order by volume_id.
-- Durable volume_key is anchored to the volume's first chapter_key (not HTML element position),
-- so inserting a new volume earlier in the catalog never collides with an existing volume's key.
function Packaging.volumes(entries)
    local groups, by_raw = {}, {}
    for _, entry in ipairs(entries or {}) do
        if entry.kind ~= "volume" then
            local raw_id = type(entry.volume_id) == "string" and entry.volume_id ~= "" and entry.volume_id or nil
            local bucket = raw_id or "__default__"
            local group = by_raw[bucket]
            if not group then
                local title = type(entry.volume_title) == "string" and entry.volume_title ~= "" and entry.volume_title
                    or (raw_id or "正文")
                local durable_key
                if raw_id and type(entry.chapter_key) == "string" and entry.chapter_key ~= "" then
                    durable_key = "vol:" .. entry.chapter_key
                else
                    durable_key = raw_id or "default"
                end
                group = {volume_key = durable_key, raw_volume_id = raw_id, volume_title = title, entries = {}}
                by_raw[bucket] = group
                groups[#groups + 1] = group
            end
            group.entries[#group.entries + 1] = entry
        end
    end
    return groups
end

-- Match catalog volumes to existing downloaded offline_volume publications strictly by bijective
-- (two-way unambiguous) chapter_key overlap. A catalog volume inherits an existing stored volume_key
-- ONLY if that stored volume is the unique best overlap for the catalog volume AND the catalog volume
-- is the unique best overlap for that stored volume (preventing split/boundary shifts from binding
-- two catalog volumes to the same downloaded volume family).
function Packaging.matchDownloadedVolumes(publications, volumes)
    local pub_chapters = {}
    for _, pub in ipairs(publications or {}) do
        if not pub.archived and pub.is_active ~= false and pub.kind == "offline_volume"
            and type(pub.volume_key) == "string" and pub.volume_key ~= "" then
            local set = pub_chapters[pub.volume_key]
            if not set then set = {}; pub_chapters[pub.volume_key] = set end
            for _, entry in ipairs(pub.entries or {}) do
                if type(entry.chapter_key) == "string" and entry.chapter_key ~= "" then
                    set[entry.chapter_key] = true
                end
            end
        end
    end
    if not next(pub_chapters) then return {} end
    -- Compute overlap matrix and best match in BOTH directions.
    local vol_best = {}   -- vol_idx -> {vkey, overlap, tied}
    local pub_best = {}   -- vkey -> {vol_idx, overlap, tied}
    for idx, vol in ipairs(volumes or {}) do
        local vb_key, vb_n, vb_tied = nil, 0, false
        for vkey, set in pairs(pub_chapters) do
            local overlap = 0
            for _, entry in ipairs(vol.entries or {}) do
                if set[entry.chapter_key] then overlap = overlap + 1 end
            end
            if overlap > 0 then
                if overlap > vb_n then vb_key, vb_n, vb_tied = vkey, overlap, false
                elseif overlap == vb_n then vb_tied = true end
                local pb = pub_best[vkey]
                if not pb or overlap > pb.overlap then
                    pub_best[vkey] = {vol_idx = idx, overlap = overlap, tied = false}
                elseif overlap == pb.overlap then
                    pb.tied = true
                end
            end
        end
        if vb_key and not vb_tied then
            vol_best[idx] = {vkey = vb_key, overlap = vb_n}
        end
    end
    local matched = {}
    for idx, vol in ipairs(volumes or {}) do
        local vb = vol_best[idx]
        local pb = vb and pub_best[vb.vkey]
        if vb and pb and not pb.tied and pb.vol_idx == idx then
            matched[#matched + 1] = {
                volume_key = vb.vkey,
                raw_volume_id = vol.raw_volume_id,
                volume_title = vol.volume_title,
                entries = vol.entries,
                matched = true,
            }
        end
    end
    return matched
end

-- Resolve safe volume_keys for ALL catalog volumes against existing downloaded offline_volume
-- publications (used by both the volume picker and updateDownloaded).
-- 1. Exact chapter-set match: if an existing active family has the exact same chapter set as a
--    catalog volume, reuse that family's stored volume_key directly (prevents duplicate families
--    on repeated downloads after a split).
-- 2. Safe bijective overlap match: an existing family may be inherited ONLY if no chapter of that
--    family missing from this catalog volume still exists in another current catalog volume
--    (so unequal splits like [1..255] -> [1..127] + [128..255] never delete the unselected half,
--    while genuine contractions where chapters left the catalog still update in place).
-- 3. Unmatched volumes whose proposed key is already occupied get a distinct deterministic key.
function Packaging.resolveVolumeTargets(publications, volumes)
    local occupied = {}
    local active_chapters = {} -- vkey -> {ck=true}
    for _, pub in ipairs(publications or {}) do
        if not pub.archived and type(pub.volume_key) == "string" and pub.volume_key ~= ""
            and pub.kind == "offline_volume" then
            occupied[pub.volume_key] = true
            if pub.is_active ~= false then
                local set = active_chapters[pub.volume_key]
                if not set then set = {}; active_chapters[pub.volume_key] = set end
                for _, entry in ipairs(pub.entries or {}) do
                    if type(entry.chapter_key) == "string" and entry.chapter_key ~= "" then
                        set[entry.chapter_key] = true
                    end
                end
            end
        end
    end
    local function sets_equal(a, b)
        local na, nb = 0, 0
        for k in pairs(a) do if not b[k] then return false end; na = na + 1 end
        for _ in pairs(b) do nb = nb + 1 end
        return na > 0 and na == nb
    end
    -- Build per-volume chapter sets and count how many catalog volumes reference each chapter.
    local vol_sets = {}
    local catalog_count = {}
    for idx, vol in ipairs(volumes or {}) do
        local s = {}
        for _, entry in ipairs(vol.entries or {}) do
            if type(entry.chapter_key) == "string" and entry.chapter_key ~= "" and not s[entry.chapter_key] then
                s[entry.chapter_key] = true
                catalog_count[entry.chapter_key] = (catalog_count[entry.chapter_key] or 0) + 1
            end
        end
        vol_sets[idx] = s
    end
    -- Step 1: exact chapter-set matches win immediately.
    local exact_by_idx = {}
    local claimed_vkeys = {}
    for idx, vol in ipairs(volumes or {}) do
        local vs = vol_sets[idx]
        for vkey, fs in pairs(active_chapters) do
            if not claimed_vkeys[vkey] and sets_equal(vs, fs) then
                exact_by_idx[idx] = {
                    volume_key = vkey, raw_volume_id = vol.raw_volume_id,
                    volume_title = vol.volume_title, entries = vol.entries, matched = true,
                }
                claimed_vkeys[vkey] = true
                break
            end
        end
    end
    -- Step 2: bijective overlap scoring ONLY over safe unclaimed families (exclude any family
    -- whose missing chapters still exist in another current catalog volume BEFORE scoring, so a
    -- retained pre-split family cannot tie-block an eligible split family from updating).
    local vol_best = {} -- idx -> {vkey, overlap, tied}
    local pub_best = {} -- vkey -> {idx, overlap, tied}
    for idx = 1, #(volumes or {}) do
        if not exact_by_idx[idx] then
            local vs = vol_sets[idx]
            local vb_key, vb_n, vb_tied = nil, 0, false
            for vkey, fs in pairs(active_chapters) do
                if not claimed_vkeys[vkey] then
                    local safe = true
                    local overlap = 0
                    for ck in pairs(fs) do
                        if vs[ck] then
                            overlap = overlap + 1
                        elseif (catalog_count[ck] or 0) > 0 then
                            safe = false; break
                        end
                    end
                    if safe and overlap > 0 then
                        if overlap > vb_n then vb_key, vb_n, vb_tied = vkey, overlap, false
                        elseif overlap == vb_n then vb_tied = true end
                        local pb = pub_best[vkey]
                        if not pb or overlap > pb.overlap then
                            pub_best[vkey] = {vol_idx = idx, overlap = overlap, tied = false}
                        elseif overlap == pb.overlap then
                            pb.tied = true
                        end
                    end
                end
            end
            if vb_key and not vb_tied then
                vol_best[idx] = {vkey = vb_key, overlap = vb_n}
            end
        end
    end
    local used_keys = {}
    for k in pairs(occupied) do used_keys[k] = true end
    local resolved = {}
    for idx, vol in ipairs(volumes or {}) do
        local chosen = exact_by_idx[idx]
        if not chosen then
            local vb = vol_best[idx]
            local pb = vb and pub_best[vb.vkey]
            if vb and pb and not pb.tied and pb.vol_idx == idx and not claimed_vkeys[vb.vkey] then
                chosen = {
                    volume_key = vb.vkey, raw_volume_id = vol.raw_volume_id,
                    volume_title = vol.volume_title, entries = vol.entries, matched = true,
                }
                claimed_vkeys[vb.vkey] = true
            end
        end
        if chosen then
            resolved[#resolved + 1] = chosen
        else
            local key = vol.volume_key
            if not key or key == "" or used_keys[key] then
                local keys = {}
                for i, entry in ipairs(vol.entries or {}) do
                    keys[i] = tostring(entry.chapter_key or i)
                end
                local base = "volset:" .. Hash.sha256(table.concat(keys, "\n")):sub(1, 24)
                key = base
                local n = 2
                while used_keys[key] do
                    key = base .. ":" .. n
                    n = n + 1
                end
            end
            used_keys[key] = true
            resolved[#resolved + 1] = {
                volume_key = key,
                raw_volume_id = vol.raw_volume_id,
                volume_title = vol.volume_title,
                entries = vol.entries,
                matched = false,
            }
        end
    end
    return resolved
end

-- Partition ordered items into consecutive slices respecting limits:
--   max_chapters, max_xhtml_bytes, max_asset_bytes.
-- Each item is {entry=..., xhtml_bytes=number, assets={{name=..., bytes=number}, ...}}.
-- Asset bytes are deduplicated within each slice by asset.name.
-- A single chapter that alone exceeds a byte cap becomes its own 1-chapter slice (never loops/fails).
function Packaging.slice(items, limits)
    if type(items) ~= "table" or #items == 0 then return {} end
    limits = limits or Packaging.PW_LIMITS
    local max_ch = math.max(1, tonumber(limits.max_chapters) or Packaging.PW_LIMITS.max_chapters)
    local max_x = tonumber(limits.max_xhtml_bytes) or Packaging.PW_LIMITS.max_xhtml_bytes
    local max_a = tonumber(limits.max_asset_bytes) or Packaging.PW_LIMITS.max_asset_bytes

    local slices = {}
    local cur, cur_x, cur_a, cur_assets = {}, 0, 0, {}

    local function flush()
        if #cur > 0 then
            slices[#slices + 1] = cur
            cur, cur_x, cur_a, cur_assets = {}, 0, 0, {}
        end
    end

    for _, item in ipairs(items) do
        local x_bytes = math.max(0, tonumber(item.xhtml_bytes) or 0)
        local added_a, item_assets = 0, {}
        for _, asset in ipairs(item.assets or {}) do
            local name = asset.name
            if name and not cur_assets[name] and not item_assets[name] then
                item_assets[name] = math.max(0, tonumber(asset.bytes) or 0)
                added_a = added_a + item_assets[name]
            end
        end
        if #cur > 0 and (#cur >= max_ch or (cur_x + x_bytes) > max_x or (cur_a + added_a) > max_a) then
            flush()
            -- Recompute asset contribution for a fresh slice.
            added_a, item_assets = 0, {}
            for _, asset in ipairs(item.assets or {}) do
                local name = asset.name
                if name and not item_assets[name] then
                    item_assets[name] = math.max(0, tonumber(asset.bytes) or 0)
                    added_a = added_a + item_assets[name]
                end
            end
        end
        cur[#cur + 1] = item
        cur_x = cur_x + x_bytes
        cur_a = cur_a + added_a
        for name, b in pairs(item_assets) do cur_assets[name] = b end
    end
    flush()
    return slices
end

local function spine_for(pub, chapter_key)
    if type(pub.chapter_to_spine) == "table" and pub.chapter_to_spine[chapter_key] then
        return pub.chapter_to_spine[chapter_key]
    end
    for i, entry in ipairs(pub.entries or {}) do
        if entry.chapter_key == chapter_key then return i end
    end
    return nil
end

-- Choose the best local publication for opening `chapter_key`.
-- Priority:
--   1. Exact match to opts.preferred_rend_id or opts.preferred_revision containing chapter_key
--   2. Active pinned offline publication (pinned == true, is_active ~= false) containing chapter_key
--   3. Exact 1-chapter online publication for chapter_key
--   4. Any other non-archived publication containing chapter_key (fallback)
-- Only non-archived publications passing opts.exists(epub_path) (if provided) are eligible.
-- Returns (publication, spine_index) or nil.
function Packaging.choosePublication(publications, chapter_key, opts)
    if type(publications) ~= "table" or type(chapter_key) ~= "string" or chapter_key == "" then return nil end
    opts = opts or {}
    local exists_fn = opts.exists
    local pref_rend = opts.preferred_rend_id
    local pref_rev = opts.preferred_revision

    local best_pref, best_pref_idx
    local best_pinned, best_pinned_idx
    local best_online, best_online_idx
    local best_any, best_any_idx

    for _, pub in ipairs(publications) do
        if not pub.archived and type(pub.epub_path) == "string" then
            -- Check chapter membership in memory BEFORE touching the filesystem with exists_fn().
            local idx = spine_for(pub, chapter_key)
            if idx and (not exists_fn or exists_fn(pub.epub_path)) then
                if not best_pref and ((pref_rend and pub.rend_id == pref_rend)
                    or (pref_rev and pub.revision == pref_rev)) then
                    best_pref, best_pref_idx = pub, idx
                end
                local is_active = pub.is_active ~= false
                if not best_pinned and pub.pinned == true and is_active then
                    best_pinned, best_pinned_idx = pub, idx
                end
                if not best_online and #(pub.entries or {}) == 1
                    and (pub.kind == nil or pub.kind == "online_chapter") then
                    best_online, best_online_idx = pub, idx
                end
                if not best_any and is_active then
                    best_any, best_any_idx = pub, idx
                end
            end
        end
    end
    if best_pref then return best_pref, best_pref_idx end
    if best_pinned then return best_pinned, best_pinned_idx end
    if best_online then return best_online, best_online_idx end
    if best_any then return best_any, best_any_idx end
    return nil
end

return Packaging
