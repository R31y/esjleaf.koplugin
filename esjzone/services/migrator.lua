-- 6-step idempotent lossless v1 -> v2 storage migrator.
--
-- Guarantees:
--  1. Every source is read through ONE confined no-follow descriptor reader (O_NOFOLLOW, no symlinked
--     ancestors beneath the data root / KOReader data dir, EOF distinguished from I/O errors, length
--     checked against the size at open). Backup blobs are hashed and decoded from the SAME read.
--  2. EPUBs and sidecars are identified by their canonical path (realpath: every symlink, "." and
--     ".." resolved; case-folded inside a case-insensitive root), never by registered spelling, so
--     aliases, relative roots and symlinked ancestors cannot misclassify them. (st_ino is not used:
--     lfs returns it as a double, which collides for 64-bit NTFS/drvfs file IDs.)
--  3. Authentication material (<root>/credentials, <root>/sessions; matched by identity and
--     case-insensitively) is NEVER copied into durable backups, so logout still deletes the only copy.
--  4. The v1 layout is resolved with the filesystem's own case semantics (vfat is case-insensitive).
--  5. A fresh staging database is built strictly from the verified backup snapshot; account-bound work
--     is imported only for its recorded owner (others are quarantined); counts are verified against
--     independently derived expectations; legacy EPUBs are re-verified against the Step 2 digests.
--  6. Activation is an atomic store-active.json rename after a durable v2 install. Any pre-activation
--     failure (including exceptions) closes handles and removes the stage and this attempt's backup;
--     once the marker is visible, the backup it names is always retained.
local bit = require("bit")
local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
if not ok_lfs then lfs = require("lfs") end
local Codec = require("esjzone.infra.codec")
local Db = require("esjzone.infra.db")
local GlobalDB = require("esjzone.infra.global_db")
local AccountDB = require("esjzone.infra.account_db")
local Epub = require("esjzone.infra.epub")
local Reading = require("esjzone.services.reading")
local Hash = require("esjzone.infra.hash")
local PosixIpc = require("esjzone.worker.posix_ipc")
local ok_sha2, Sha2 = pcall(require, "ffi/sha2")
local ok_datastorage, DataStorage = pcall(require, "datastorage")

local Migrator = {}

local ACTIVE_MARKER = "store-active.json"
local V2_VERSION = 2
local STREAM_CHUNK = 65536
local MAX_SNAPSHOT_BYTES = 4 * 1024 * 1024
local MARKER_MAX_BYTES = 65536
local backup_seq = 0
local temp_seq = 0

local function fail(code, message)
    return nil, {code = code, message = message, retryable = false}
end

local function new_run_state()
    return {bases = {}, read_fault = nil, backup_dir = nil, stage_dir = nil, handles = {},
        root = nil, secret_dirs = {}, ci = false, dircache = {}}
end
local run_state = new_run_state()

local function is_enoent(msg, code)
    return code == 2 or (code == nil and type(msg) == "string" and msg:find("No such file", 1, true) ~= nil)
end

local function symlink_mode(path)
    if not path then return nil end
    if type(lfs.symlinkattributes) == "function" then
        return lfs.symlinkattributes(path, "mode")
    end
    return lfs.attributes(path, "mode")
end

local function dir_exists(path)
    return symlink_mode(path) == "directory"
end

local function file_exists(path)
    return symlink_mode(path) == "file"
end

-- Logical v1 layout key: the filesystem's own case semantics (folded on case-insensitive vfat).
local function fold(rel)
    return run_state.ci and rel:lower() or rel
end

local function is_record(t)
    return type(t) == "table" and t ~= Codec.null
end

local function shallow_copy(t)
    local out = {}
    for k, v in pairs(t) do out[k] = v end
    return out
end

local function rand_hex(nbytes)
    local f = io.open("/dev/urandom", "rb")
    local raw = f and f:read(nbytes)
    if f then f:close() end
    if not raw or #raw ~= nbytes then return nil end
    return (raw:gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

local function list_dir_cached(dir)
    local c = run_state.dircache[dir]
    if c ~= nil then return c end
    local names = {}
    local ok = pcall(function() for n in lfs.dir(dir) do names[n] = true end end)
    c = ok and names or false
    run_state.dircache[dir] = c
    return c
end

-- Rewrite every component of an absolute, already-resolved path to its ON-DISK spelling. Since the
-- path resolved, a component without an exact directory entry can only exist on a case-insensitive
-- filesystem; its unique case-insensitive entry is the true name. This canonicalizes vfat case
-- aliases (inside OR outside the plugin root) without assuming every mount is case-insensitive,
-- and without st_ino (doubles in lfs; regenerated on vfat inode eviction).
-- FAIL-CLOSED (returns nil): a component that resolved but matches no entry exactly and no unique
-- entry case-insensitively is another alias form (e.g. a vfat 8.3 short name such as
-- CREDEN~1 for credentials), whose true name cannot be established from the listing. An
-- unlistable directory is accepted only OUTSIDE the plugin root (inside it, we list everything).
local function ondisk_case(real)
    if type(real) ~= "string" or real:sub(1, 1) ~= "/" then return nil end
    local root_l = run_state.root and (run_state.root:lower() .. "/") or nil
    local out = ""
    for comp in real:gmatch("[^/]+") do
        local parent = out == "" and "/" or out
        local names = list_dir_cached(parent)
        local chosen = comp
        if names then
            if not names[comp] then
                local lc, match, count = comp:lower(), nil, 0
                for n in pairs(names) do
                    if n:lower() == lc then match = n; count = count + 1 end
                end
                if count ~= 1 then return nil end
                chosen = match
            end
        elseif root_l and (parent:lower() .. "/"):sub(1, #root_l) == root_l then
            return nil
        end
        out = out .. "/" .. chosen
    end
    return out == "" and "/" or out
end

-- Test-only: evaluate ondisk_case against a synthetic directory listing (8.3 aliases cannot be
-- created portably on the CI filesystem). Never used by Migrator.run.
function Migrator._ondiskCaseForTest(real, listing, root)
    local saved = run_state
    run_state = new_run_state()
    run_state.dircache, run_state.root = listing, root
    local ok, res = pcall(ondisk_case, real)
    run_state = saved
    if not ok then error(res, 0) end
    return res
end

-- Identity key of a resolved path: its canonical on-disk spelling.
local function identity_key(real)
    return ondisk_case(real)
end

-- Resolve a path to {real, id, mode}; why = "missing" | "error".
local function resolve(path)
    local rp, rerr = PosixIpc.realpath(path)
    if not rp then
        if rerr == "ENOENT" then return nil, "missing" end
        return nil, "error", rerr
    end
    local mode, msg, code = lfs.attributes(rp, "mode")
    if mode == nil then return nil, is_enoent(msg, code) and "missing" or "error", msg end
    -- Every later check (secret, managed tree, identity) uses the VERIFIED on-disk spelling.
    local od = identity_key(rp)
    if not od then return nil, "error", "無法確認磁碟上的真實檔名（短檔名或其他別名）：" .. tostring(rp) end
    return {real = od, id = od, mode = mode}
end

-- Migrator-managed trees under the root (installed/staged/retired v2, backups): a live EPUB or
-- sidecar inside one could be rotated away during installation, so it is refused up front.
local function is_managed_real(real)
    local root = run_state.root
    if not root or type(real) ~= "string" then return false end
    local lr, lp = root:lower() .. "/", real:lower()
    if lp:sub(1, #lr) ~= lr then return false end
    local top = lp:sub(#lr + 1):match("^([^/]+)")
    return top ~= nil and (top == "v2" or top:match("^v2%.") ~= nil or top:match("^v1%-backup%-") ~= nil)
end

-- A canonical path is secret when it is, or lies beneath, a canonical secret directory.
-- Compared case-insensitively (conservative on case-sensitive filesystems).
local function is_secret_real(real)
    if type(real) ~= "string" then return false end
    local lp = real:lower()
    for _, sdir in ipairs(run_state.secret_dirs) do
        if lp == sdir or lp:sub(1, #sdir + 1) == sdir .. "/" then return true end
    end
    return false
end

-- Reject any symlinked component beneath every confined base containing the path.
local function has_symlink_ancestor(path)
    for _, base in ipairs(run_state.bases) do
        local prefix = base .. "/"
        if path:sub(1, #prefix) == prefix then
            if symlink_mode(base) == "link" then return true end
            local cur = base
            for comp in path:sub(#prefix + 1):gmatch("[^/]+") do
                cur = cur .. "/" .. comp
                if symlink_mode(cur) == "link" then return true end
            end
        end
    end
    return false
end

local function sync_dir(path, sync_api)
    if not sync_api or type(sync_api.fsyncDirectory) ~= "function" then return true end
    local ok, res = pcall(sync_api.fsyncDirectory, path)
    if not ok or not res then
        return fail("STORAGE_DURABILITY", "無法同步目錄到儲存裝置：" .. tostring(path))
    end
    return true
end

local function mkdir_p(path)
    if dir_exists(path) then return true end
    if symlink_mode(path) ~= nil then
        return fail("MIGRATION_UNSAFE_PATH", "路徑已存在且非一般目錄：" .. tostring(path))
    end
    local parent = path:match("^(.*)/[^/]+$")
    if parent and parent ~= path and parent ~= "" then
        local ok, e = mkdir_p(parent)
        if not ok then return nil, e end
    end
    local ok = lfs.mkdir(path)
    if not ok and not dir_exists(path) then
        return fail("DISK_FULL", "無法建立目錄：" .. tostring(path))
    end
    return true
end

-- Stream a regular file through `on_chunk` via a confined no-follow descriptor. The descriptor is
-- always closed (also on exceptions); EOF is distinguished from I/O errors; total must equal the
-- size observed at open. on_chunk may return nil, err to abort.
local function stream_file(path, on_chunk)
    if not file_exists(path) or has_symlink_ancestor(path) then
        return fail("MIGRATION_READ_FAILED", "檔案不存在、非一般檔案或路徑含符號連結：" .. tostring(path))
    end
    local fd, oerr = PosixIpc.openReadNoFollow(path)
    if not fd then return fail("MIGRATION_READ_FAILED", "無法開啟檔案（" .. tostring(oerr) .. "）：" .. tostring(path)) end
    local expected_size = oerr
    local ok, total, err = pcall(function()
        local t = 0
        while true do
            local chunk, rerr
            if run_state.read_fault and run_state.read_fault(path, t) then
                chunk, rerr = nil, "READ_ERRNO_5"
            else
                chunk, rerr = PosixIpc.readFd(fd, STREAM_CHUNK)
            end
            if chunk == nil then
                return fail("MIGRATION_READ_FAILED", "讀取檔案時發生 I/O 錯誤（" .. tostring(rerr) .. "）：" .. tostring(path))
            end
            if chunk == "" then break end
            t = t + #chunk
            if t > expected_size then
                return fail("MIGRATION_READ_FAILED", "檔案在讀取期間變大：" .. tostring(path))
            end
            local ok_c, ce = on_chunk(chunk)
            if not ok_c then return nil, ce end
        end
        if t ~= expected_size then
            return fail("MIGRATION_READ_FAILED", string.format("檔案讀取不完整（%d / %d 位元組）：%s", t, expected_size, tostring(path)))
        end
        return t
    end)
    PosixIpc.close(fd)
    if not ok then return fail("MIGRATION_READ_FAILED", "讀取檔案失敗：" .. tostring(total)) end
    if total == nil then return nil, err end
    return total
end

local function stream_hash_file(path)
    local h = Hash.newSha256()
    local size, err = stream_file(path, function(chunk) h:update(chunk); return true end)
    if not size then return nil, err end
    return h:finish(), size
end

-- Stream-copy src -> dst (exclusive 0600 O_CREAT|O_EXCL|O_NOFOLLOW) and verify dst by reading it back.
local function stream_copy_and_verify(src, dst, sync_api)
    local fd, oerr = PosixIpc.openExclusiveWrite(dst)
    if not fd then
        return fail("DISK_FULL", "無法獨占建立備份物件：" .. tostring(oerr))
    end
    local h_src = Hash.newSha256()
    local ok, src_size, serr = pcall(stream_file, src, function(chunk)
        h_src:update(chunk)
        local w_ok, w_err = PosixIpc.writeFdAll(fd, chunk)
        if not w_ok then return fail("DISK_FULL", "寫入備份物件失敗：" .. tostring(w_err)) end
        return true
    end)
    if not ok or not src_size then
        PosixIpc.close(fd)
        os.remove(dst)
        if not ok then return fail("MIGRATION_READ_FAILED", tostring(src_size)) end
        return nil, serr
    end
    if sync_api ~= false and not PosixIpc.fsyncFd(fd) then
        PosixIpc.close(fd)
        os.remove(dst)
        return fail("STORAGE_DURABILITY", "無法 fsync 備份物件：" .. tostring(dst))
    end
    PosixIpc.close(fd)

    local src_hash = h_src:finish()
    local dst_hash, dst_size = stream_hash_file(dst)
    if not dst_hash or dst_hash ~= src_hash or dst_size ~= src_size then
        os.remove(dst)
        return fail("MIGRATION_BACKUP_MISMATCH", "備份檔案校驗不一致：" .. tostring(src))
    end
    return {size = src_size, sha256 = src_hash}
end

-- KOReader util.partialMD5-compatible digest, computed through a checked no-follow descriptor
-- (read errors propagate instead of silently ending the sampling).
local function partial_md5(path)
    if not (ok_sha2 and type(Sha2) == "table" and type(Sha2.md5) == "function") then
        return fail("MIGRATION_READ_FAILED", "ffi/sha2 md5 不可用，無法定位 hashdocsettings 註記")
    end
    local fd, oerr = PosixIpc.openReadNoFollow(path)
    if not fd then return fail("MIGRATION_READ_FAILED", "無法開啟 EPUB 計算 partial MD5（" .. tostring(oerr) .. "）") end
    local ok, digest, err = pcall(function()
        local update = Sha2.md5()
        local step, size = 1024, 1024
        for i = -1, 10 do
            local off = bit.lshift(step, 2 * i) -- identical to util.partialMD5 (i = -1 -> offset 0)
            if not PosixIpc.seekFd(fd, off) then
                return fail("MIGRATION_READ_FAILED", "partial MD5 定位失敗：" .. tostring(path))
            end
            local parts, got = {}, 0
            while got < size do
                local chunk, rerr = PosixIpc.readFd(fd, size - got)
                if chunk == nil then return fail("MIGRATION_READ_FAILED", "partial MD5 讀取錯誤：" .. tostring(rerr)) end
                if chunk == "" then break end
                parts[#parts + 1] = chunk
                got = got + #chunk
            end
            if got == 0 then break end
            update(table.concat(parts))
        end
        return update()
    end)
    PosixIpc.close(fd)
    if not ok then return fail("MIGRATION_READ_FAILED", tostring(digest)) end
    if digest == nil then return nil, err end
    return digest
end

-- Exclusive temp write + atomic rename (+ on_renamed hook) + directory fsync.
-- A failed fsync AFTER the rename is reported distinctly when requested.
local function write_atomic_json(path, value, sync_api, mark_post_rename_sync, on_renamed, max_bytes)
    local ok_enc, raw = pcall(Codec.encode, value)
    if not ok_enc then return fail("STORAGE_INVALID", "無法編碼 JSON：" .. tostring(raw)) end
    if max_bytes and #raw > max_bytes then
        return fail("STORAGE_INVALID", "JSON 超過允許大小：" .. tostring(path))
    end
    local dir = path:match("^(.*)/[^/]+$")
    if dir then
        local ok_d, de = mkdir_p(dir)
        if not ok_d then return nil, de end
    end
    temp_seq = temp_seq + 1
    local tmp = string.format("%s.tmp-%d-%d", path, PosixIpc.getpid(), temp_seq)
    if PosixIpc.available() then
        local w_ok, w_err = PosixIpc.writeExclusiveFile(tmp, raw, sync_api ~= false)
        if not w_ok then return fail("DISK_FULL", "寫入暫存檔失敗：" .. tostring(w_err)) end
    else
        local f = io.open(tmp, "wb")
        if not f then return fail("DISK_FULL", "無法寫入暫存檔：" .. tostring(tmp)) end
        local w_ok = f:write(raw)
        local fl_ok = w_ok and f:flush()
        local c_ok = f:close()
        if not w_ok or not fl_ok or not c_ok then
            os.remove(tmp)
            return fail("DISK_FULL", "寫入檔案失敗：" .. tostring(path))
        end
    end
    if not os.rename(tmp, path) then
        os.remove(tmp)
        return fail("STORAGE_WRITE", "原子替換檔案失敗：" .. tostring(path))
    end
    if on_renamed then on_renamed() end
    if dir then
        local ok_ds, dse = sync_dir(dir, sync_api)
        if not ok_ds then
            if mark_post_rename_sync then
                return fail("POST_ACTIVATION_SYNC_FAILED", "切換標記已可見但目錄同步失敗：" .. tostring(dse and dse.message))
            end
            return nil, dse
        end
    end
    return true
end

-- No-follow walk. Stat/enumeration errors propagate (never mistaken for absence). A symlink is
-- REFUSED, not skipped: v1 (and KOReader) would follow it, so treating it as absent could silently
-- select an older .bak or miss data. (vfat has no symlinks, so this never triggers on a Kindle.)
-- Special files are skipped. Top-level skips compare case-insensitively.
local function walk_files_nofollow(base_dir, rel_prefix, skip_top, out)
    local bmode, bmsg, bcode = symlink_mode(base_dir)
    if bmode == nil then
        if is_enoent(bmsg, bcode) then return true end
        return fail("MIGRATION_READ_FAILED", "無法檢查目錄：" .. tostring(base_dir) .. "（" .. tostring(bmsg) .. "）")
    end
    if bmode == "link" then
        -- A linked walk base (e.g. a sidecar .sdr directory) would be followed by KOReader.
        return fail("MIGRATION_UNSAFE_PATH", "目錄為符號連結，已拒絕遷移：" .. tostring(base_dir))
    end
    if bmode ~= "directory" then return true end
    local names = {}
    local ok_it, it_err = pcall(function()
        for name in lfs.dir(base_dir) do
            if name ~= "." and name ~= ".." then names[#names + 1] = name end
        end
    end)
    if not ok_it then
        return fail("MIGRATION_READ_FAILED", "無法列出目錄：" .. tostring(base_dir) .. "（" .. tostring(it_err) .. "）")
    end
    table.sort(names)
    for _, name in ipairs(names) do
        local lname = name:lower()
        local skipped = rel_prefix == "" and skip_top and (
            skip_top[lname]
            or lname:match("^v1%-backup%-")
            or lname:match("^v2%.staging%-")
            or lname:match("^v2%.old%-")
            or lname:match("^%.esj%-case%-")
            or lname:match("^store%-active%.json")
        )
        if not skipped then
            local full = base_dir .. "/" .. name
            local rel = rel_prefix == "" and name or (rel_prefix .. "/" .. name)
            local mode, msg = symlink_mode(full)
            if mode == nil then
                return fail("MIGRATION_READ_FAILED", "無法檢查項目：" .. tostring(full) .. "（" .. tostring(msg) .. "）")
            elseif mode == "link" then
                return fail("MIGRATION_UNSAFE_PATH", "v1 資料中含符號連結，已拒絕遷移：" .. tostring(full))
            elseif mode == "directory" then
                local ok_w, we = walk_files_nofollow(full, rel, nil, out)
                if not ok_w then return nil, we end
            elseif mode == "file" then
                out[#out + 1] = {full = full, rel = rel}
            end
        end
    end
    return true
end

-- KOReader sidecar location bases: the running profile plus an explicit koreader_data_dir.
local function sidecar_bases(koreader_data_dir)
    local docsettings, hashdirs, histdirs = {}, {}, {}
    if ok_datastorage and type(DataStorage) == "table" then
        for _, pair in ipairs({{"getDocSettingsDir", docsettings}, {"getDocSettingsHashDir", hashdirs}, {"getHistoryDir", histdirs}}) do
            local fn = DataStorage[pair[1]]
            if type(fn) == "function" then
                local ok, d = pcall(fn, DataStorage)
                if ok and type(d) == "string" and #d > 0 then pair[2][#pair[2] + 1] = d end
            end
        end
    end
    if type(koreader_data_dir) == "string" and #koreader_data_dir > 0 then
        docsettings[#docsettings + 1] = koreader_data_dir .. "/docsettings"
        hashdirs[#hashdirs + 1] = koreader_data_dir .. "/hashdocsettings"
        histdirs[#histdirs + 1] = koreader_data_dir .. "/history"
    end
    return docsettings, hashdirs, histdirs
end

-- Discover ALL KOReader sidecars of one EPUB, for EVERY registered spelling of its path (KOReader
-- derives doc/dir/history locations from the literal path string) plus its canonical path:
-- <doc>.sdr, docsettings/<path>.sdr, hashdocsettings/<xx>/<partialMD5>.sdr, legacy history
-- [#dir#] name.lua[.old], and <doc>.kpdfview.lua. Nothing is opened or executed as Lua.
-- Sidecars are deduplicated by filesystem identity; secret paths are never collected.
local function collect_sdr_files(epub, koreader_data_dir, seen_ids, out)
    local docsettings, hashdirs, histdirs = sidecar_bases(koreader_data_dir)
    local dirs_to_scan, files_to_check = {}, {}
    local spellings, seen_sp = {}, {}
    for _, s in ipairs(epub.spellings) do
        if not seen_sp[s] then seen_sp[s] = true; spellings[#spellings + 1] = s end
    end
    if not seen_sp[epub.real] then spellings[#spellings + 1] = epub.real end

    for _, s in ipairs(spellings) do
        local no_ext = s:match("(.*)%.") or s -- KOReader DocSettings:getSidecarDir
        dirs_to_scan[#dirs_to_scan + 1] = no_ext .. ".sdr"
        dirs_to_scan[#dirs_to_scan + 1] = s .. ".sdr"
        -- KOReader concatenates DOCSETTINGS_DIR .. path literally (relative spellings included).
        for _, d in ipairs(docsettings) do dirs_to_scan[#dirs_to_scan + 1] = d .. no_ext .. ".sdr" end
        local hist_name = "[" .. (s:gsub("(.*/)([^/]+)", "%1] %2"):gsub("/", "#")) .. ".lua"
        for _, h in ipairs(histdirs) do
            files_to_check[#files_to_check + 1] = h .. "/" .. hist_name
            files_to_check[#files_to_check + 1] = h .. "/" .. hist_name .. ".old"
        end
        files_to_check[#files_to_check + 1] = s .. ".kpdfview.lua"
    end
    if #hashdirs > 0 then
        local hsh, he = partial_md5(epub.real)
        if not hsh then return nil, he end
        for _, d in ipairs(hashdirs) do
            dirs_to_scan[#dirs_to_scan + 1] = string.format("%s/%s/%s.sdr", d, hsh:sub(1, 2), hsh)
        end
    end

    local function add(path)
        local r, why, msg = resolve(path)
        if not r then
            if why == "missing" then return true end
            return fail("MIGRATION_READ_FAILED", "無法解析註記檔：" .. tostring(path) .. "（" .. tostring(msg) .. "）")
        end
        if r.mode ~= "file" or is_secret_real(r.real) or seen_ids[r.id] then return true end
        if is_managed_real(r.real) then
            return fail("MIGRATION_UNSAFE_PATH", "註記檔位於遷移管理目錄中：" .. tostring(path))
        end
        seen_ids[r.id] = true
        out[#out + 1] = r.real
        return true
    end

    local scanned = {}
    for _, d in ipairs(dirs_to_scan) do
        if not scanned[d] then
            scanned[d] = true
            local found = {}
            local ok_w, we = walk_files_nofollow(d, "", nil, found) -- absent -> ok; stat error -> fail
            if not ok_w then return nil, we end
            for _, item in ipairs(found) do
                local ok_a, ae = add(item.full)
                if not ok_a then return nil, ae end
            end
        end
    end
    for _, fpath in ipairs(files_to_check) do
        local mode, msg, code = symlink_mode(fpath)
        if mode == nil and not is_enoent(msg, code) then
            return fail("MIGRATION_READ_FAILED", "無法檢查註記檔：" .. tostring(fpath) .. "（" .. tostring(msg) .. "）")
        end
        if mode == "link" then
            return fail("MIGRATION_UNSAFE_PATH", "註記檔為符號連結，已拒絕遷移：" .. tostring(fpath))
        end
        if mode == "file" then
            local ok_a, ae = add(fpath)
            if not ok_a then return nil, ae end
        end
    end
    return true
end

-- Decode one v1 Store envelope. Reasons: ok | invalid | schema.
local function decode_envelope(raw)
    if not raw or #raw > MAX_SNAPSHOT_BYTES then return nil, "invalid" end
    local ok, env = pcall(Codec.decode, raw)
    if ok and type(env) == "table" and env.schema_version ~= nil and env.schema_version ~= 1 then
        return nil, "schema"
    end
    if not ok or type(env) ~= "table" or env.schema_version ~= 1 or env.value == nil then
        return nil, "invalid"
    end
    return env.value, "ok"
end

-- Read a live v1 envelope (prescan) through the confined reader. Reasons: ok|missing|error|invalid|schema.
local function read_v1_envelope_file(path)
    local mode, msg, code = symlink_mode(path)
    if mode == nil then return nil, is_enoent(msg, code) and "missing" or "error" end
    if mode ~= "file" then return nil, "error" end
    local parts, total = {}, 0
    local size, serr = stream_file(path, function(chunk)
        total = total + #chunk
        if total > MAX_SNAPSHOT_BYTES then return nil, "too_big" end
        parts[#parts + 1] = chunk
        return true
    end)
    if not size then return nil, serr == "too_big" and "invalid" or "error" end
    return decode_envelope(table.concat(parts))
end

-- Hash AND collect a backup blob in ONE read; verify against the Step 2 manifest; decode THAT
-- buffer. Oversized blobs are hashed to the end without retaining the excess.
-- Returns value, reason ("ok"|"invalid"|"schema"|"tampered"), digest.
local function read_verified_blob(rec)
    local h = Hash.newSha256()
    local parts, kept, oversized = {}, 0, false
    local size = stream_file(rec.blob_path, function(chunk)
        h:update(chunk)
        if not oversized then
            if kept + #chunk > MAX_SNAPSHOT_BYTES then
                oversized, parts = true, nil
            else
                parts[#parts + 1] = chunk
                kept = kept + #chunk
            end
        end
        return true
    end)
    if not size then return nil, "tampered" end
    local digest = h:finish()
    if digest ~= rec.sha256 or size ~= rec.size then return nil, "tampered" end
    if oversized then return nil, "invalid", digest end
    local val, reason = decode_envelope(table.concat(parts))
    return val, reason, digest
end

-- Resolve a logical snapshot from the verified backup map (valid primary > valid .bak; the .bak is
-- used only when the primary's VERIFIED original bytes were invalid).
-- Returns value, selected_rel, digest | nil, err | nil, nil (absent).
local function read_v1_from_backup(blob_by_rel, rel_key)
    local primary_rel = rel_key .. ".json"
    local bak_rel = rel_key .. ".json.bak"
    local p_rec = blob_by_rel[primary_rel]
    local b_rec = blob_by_rel[bak_rel]
    if not p_rec and not b_rec then return nil, nil end

    if p_rec then
        local p_val, p_reason, p_hash = read_verified_blob(p_rec)
        if p_reason == "tampered" then
            return fail("MIGRATION_VERIFY_FAILED", "備份物件與 Step 2 清單摘要不符：" .. primary_rel)
        end
        if p_reason == "ok" then return p_val, primary_rel, p_hash end
        if p_reason == "schema" then
            return fail("SCHEMA_UNSUPPORTED", "v1 快照版本不受支援（已拒絕降級）：" .. primary_rel)
        end
    end
    if b_rec then
        local b_val, b_reason, b_hash = read_verified_blob(b_rec)
        if b_reason == "tampered" then
            return fail("MIGRATION_VERIFY_FAILED", "備份物件與 Step 2 清單摘要不符：" .. bak_rel)
        end
        if b_reason == "ok" then return b_val, bak_rel, b_hash end
        if b_reason == "schema" then
            return fail("SCHEMA_UNSUPPORTED", "v1 備份快照版本不受支援：" .. bak_rel)
        end
    end
    return fail("STORAGE_CORRUPT", "v1 快照損壞且無可用備份：" .. primary_rel)
end

-- Enumerate logical keys directly under a (folded) prefix in the backup map.
local function list_backup_keys(blob_by_rel, prefix)
    local keys, seen = {}, {}
    local plen = #prefix
    for rel in pairs(blob_by_rel) do
        if rel:sub(1, plen) == prefix then
            local tail = rel:sub(plen + 1)
            if not tail:find("/", 1, true) then
                local stem = tail:match("^(.+)%.json$") or tail:match("^(.+)%.json%.bak$")
                if stem and not seen[stem] then
                    seen[stem] = true
                    keys[#keys + 1] = stem
                end
            end
        end
    end
    table.sort(keys)
    return keys
end

local function remove_tree(dir)
    if not dir_exists(dir) then return end
    for name in lfs.dir(dir) do
        if name ~= "." and name ~= ".." then
            local full = dir .. "/" .. name
            if symlink_mode(full) == "directory" then
                remove_tree(full)
            else
                os.remove(full)
            end
        end
    end
    pcall(lfs.rmdir, dir)
end

-- Strict activation marker reader: only ENOENT means "v1"; any other stat error fails closed.
function Migrator.activeVersion(root)
    local marker_path = root:gsub("[/\\]+$", "") .. "/" .. ACTIVE_MARKER
    local mode, stat_msg, stat_code = symlink_mode(marker_path)
    if mode == nil then
        if is_enoent(stat_msg, stat_code) then return 1, nil end
        return fail("STORAGE_CORRUPT", "無法檢查 store-active.json：" .. tostring(stat_msg))
    end
    if mode ~= "file" then
        return fail("STORAGE_CORRUPT", "store-active.json 不是一般檔案")
    end
    local f = io.open(marker_path, "rb")
    if not f then return fail("STORAGE_CORRUPT", "無法讀取 store-active.json") end
    local raw = f:read(MARKER_MAX_BYTES + 1)
    f:close()
    if not raw then return fail("STORAGE_CORRUPT", "讀取 store-active.json 失敗") end
    if #raw > MARKER_MAX_BYTES then return fail("STORAGE_CORRUPT", "store-active.json 超過大小上限") end
    local ok, data = pcall(Codec.decode, raw)
    if not ok or type(data) ~= "table"
        or type(data.schema_version) ~= "number" or data.schema_version % 1 ~= 0
        or type(data.active_version) ~= "number" or data.active_version % 1 ~= 0 then
        return fail("STORAGE_CORRUPT", "store-active.json 欄位損壞")
    end
    if data.schema_version > V2_VERSION or data.active_version > V2_VERSION then
        return fail("SCHEMA_UNSUPPORTED", "store-active.json 版本高於目前插件支援範圍")
    end
    if data.schema_version < 1 or data.active_version < 1 then
        return fail("STORAGE_CORRUPT", "store-active.json 版本數值無效")
    end
    return data.active_version, data
end

local function is_array(t)
    if type(t) ~= "table" then return false end
    local n = 0
    for k in pairs(t) do
        if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then return false end
        n = n + 1
    end
    return n == #t
end

-- A JSON `null` decodes to the shared Codec.null sentinel; it is never a legitimate list.
-- v1's empty list encodes as `[]`, which decodes to a fresh table.
local function is_list(t)
    return t ~= Codec.null and is_array(t)
end

local function validate_chapters(list, label)
    if list == nil then return true end
    if not is_list(list) then return fail("STORAGE_CORRUPT", label .. " 不是章節陣列") end
    for j, ch in ipairs(list) do
        if not is_record(ch) or type(ch.chapter_key) ~= "string" or #ch.chapter_key == 0 then
            return fail("STORAGE_CORRUPT", string.format("%s 第 %d 章缺少 chapter_key", label, j))
        end
    end
    return true
end

local function validate_publications(pubs, where)
    if pubs == nil then return true end
    if not is_list(pubs) then return fail("STORAGE_CORRUPT", "publications/index 不是陣列：" .. where) end
    for i, pub in ipairs(pubs) do
        if not is_record(pub) or type(pub.epub_path) ~= "string" or #pub.epub_path == 0 then
            return fail("STORAGE_CORRUPT", string.format("publications/index 第 %d 項缺少 epub_path：%s", i, where))
        end
        local ok_c, ce = validate_chapters(pub.entries, string.format("publications/index[%d].entries (%s)", i, where))
        if not ok_c then return nil, ce end
    end
    return true
end

local function validate_jobs(jobs, where)
    if jobs == nil then return true end
    if not is_list(jobs) then return fail("STORAGE_CORRUPT", "jobs/index 不是陣列：" .. where) end
    for i, job in ipairs(jobs) do
        if not is_record(job) or type(job.job_id) ~= "string" or #job.job_id == 0 then
            return fail("STORAGE_CORRUPT", string.format("jobs/index 第 %d 項缺少 job_id：%s", i, where))
        end
        if job.publication ~= nil and (not is_record(job.publication)
            or type(job.publication.epub_path) ~= "string" or #job.publication.epub_path == 0) then
            return fail("STORAGE_CORRUPT", string.format("jobs/index 第 %d 項的 publication 缺少 epub_path：%s", i, where))
        end
        local ok_c, ce = validate_chapters(job.selected_chapters, string.format("jobs/index[%d].selected_chapters (%s)", i, where))
        if not ok_c then return nil, ce end
        if job.publication then
            ok_c, ce = validate_chapters(job.publication.entries, string.format("jobs/index[%d].publication.entries (%s)", i, where))
            if not ok_c then return nil, ce end
        end
    end
    return true
end

-- A usable record identifier: a non-empty string or a number (never the Codec.null sentinel).
local function id_str(v)
    if type(v) == "number" then return tostring(v) end
    if type(v) == "string" and #v > 0 then return v end
    return nil
end

-- Job states in which v1 will retry failed chapters on its next step without user action.
local RUNNABLE_JOB_STATES = {QUEUED = true, FETCH_CHAPTERS = true}

-- Order-sensitive signature of every persisted spine field.
local function spine_sig(entries)
    local parts = {}
    for i, ch in ipairs(entries or {}) do
        parts[i] = table.concat({tostring(ch.chapter_key), tostring(ch.title or ch.chapter_key),
            tostring(ch.content_revision or ""), tostring(ch.source_url or ""), tostring(ch.href or "")}, "\31")
    end
    return table.concat(parts, "\30")
end

local function validate_search_list(list, label)
    if not is_list(list) then return fail("STORAGE_CORRUPT", label .. " 不是字串陣列") end
    for _, q in ipairs(list) do
        if type(q) ~= "string" then return fail("STORAGE_CORRUPT", label .. " 含非字串項目") end
    end
    return true
end

-- Exclusively create a brand-new staging directory with an unpredictable name.
local function make_stage_dir(root, clock)
    for attempt = 1, 16 do
        local rnd = rand_hex(8)
        if not rnd then return fail("ENTROPY_UNAVAILABLE", "無法從 /dev/urandom 取得隨機數") end
        temp_seq = temp_seq + 1
        local cand = string.format("%s/v2.staging-%d-%d-%d-%s", root, clock(), temp_seq, attempt, rnd)
        if PosixIpc.available() then
            if PosixIpc.mkdirPrivateExclusive(cand) then return cand end
        elseif symlink_mode(cand) == nil and lfs.mkdir(cand) then
            return cand
        end
    end
    return fail("DISK_FULL", "無法獨占建立 v2 暫存資料庫目錄")
end

-- Probe the root filesystem's name semantics (vfat on Kindle is case-insensitive).
local function probe_case_insensitive(root)
    local rnd = rand_hex(6)
    if not rnd then return nil end
    local name = ".esj-case-" .. rnd .. "-ab"
    local path = root .. "/" .. name
    if not PosixIpc.mkdirPrivateExclusive(path) then return nil end
    local mode, msg, code = symlink_mode(root .. "/" .. name:upper())
    pcall(lfs.rmdir, path)
    if mode == "directory" then return true end
    if mode == nil and is_enoent(msg, code) then return false end
    return nil -- inconclusive lookup error: never guess the semantics
end

-- Top-level v1 entries NEVER copied into backups (compared case-insensitively). Authentication
-- material stays only in its live location, so logout / "forget password" delete the only copy.
local SKIP_TOP = {v2 = true, staging = true, credentials = true, sessions = true}
local SECRET_DIRS = {credentials = true, sessions = true}

local run_impl

-- Execute the 6-step idempotent lossless v1 -> v2 migration.
function Migrator.run(opts)
    assert(type(opts) == "table" and type(opts.root) == "string" and #opts.root > 0, "Migrator root required")
    run_state = new_run_state()
    run_state.read_fault = opts._inject_read_error
    local function finish(r1, r2)
        if r1 == nil then
            for _, h in ipairs(run_state.handles) do pcall(h.close, h) end
            if run_state.stage_dir then remove_tree(run_state.stage_dir) end
            if run_state.backup_dir then remove_tree(run_state.backup_dir) end
        end
        run_state = new_run_state()
        return r1, r2
    end
    local ok, r1, r2 = pcall(run_impl, opts)
    if not ok then
        return finish(fail("MIGRATION_INTERNAL", tostring(r1)))
    end
    return finish(r1, r2)
end

run_impl = function(opts)
    local clock = opts.clock or os.time
    local sync_api = opts.sync
    if sync_api == nil then
        local ok_u, ffiutil = pcall(require, "ffi/util")
        if ok_u then sync_api = ffiutil end
    end
    local journal_mode = opts.journal_mode
    local input_root = opts.root:gsub("[/\\]+$", "")
    if input_root == "" then return fail("MIGRATION_UNSAFE_PATH", "無效的資料根目錄") end

    -- Step 1: Freeze boundary & marker preflight
    local cur_ver, marker_or_err = Migrator.activeVersion(input_root)
    if cur_ver == nil then return nil, marker_or_err end
    if cur_ver == V2_VERSION then
        -- A previous run may have made the marker visible but failed its directory fsync:
        -- re-establish durability before reporting success.
        local ok_s, se = sync_dir(input_root, sync_api)
        if not ok_s then
            return fail("POST_ACTIVATION_SYNC_FAILED", "切換標記目錄同步失敗：" .. tostring(se and se.message))
        end
        -- A partial or mixed restore can bring back the marker with a missing, damaged or
        -- foreign database: verify presence, page integrity and on-disk account ownership.
        if not Db.available() then
            return fail("SQLITE_UNAVAILABLE", "SQLite3 不可用，無法驗證已啟用的 v2 儲存")
        end
        local gdb_chk, ge_chk = GlobalDB.open(input_root .. "/v2/global.sqlite3", {mode = "ro"})
        if not gdb_chk then
            return fail("STORAGE_CORRUPT", "v2 已啟用但全域資料庫缺失或無效：" .. tostring(ge_chk and ge_chk.message))
        end
        local gic, gice = gdb_chk:integrityCheck()
        local regs, rerr_chk
        if gic then regs, rerr_chk = gdb_chk:listAccounts() end
        gdb_chk:close()
        if not gic then
            return fail("STORAGE_CORRUPT", "v2 全域資料庫完整性檢查失敗：" .. tostring(gice and gice.message))
        end
        if not regs then return nil, rerr_chk end
        for _, row in ipairs(regs) do
            local key = tostring(row[1])
            local adb_chk, ae_chk = AccountDB.open(input_root .. "/v2/accounts/" .. key .. "/account.sqlite3",
                {mode = "ro", account_key = key})
            if not adb_chk then
                return fail("STORAGE_CORRUPT", "v2 帳號資料庫缺失、無效或不屬於此帳號：" .. key .. "（" .. tostring(ae_chk and ae_chk.message) .. "）")
            end
            local aic, aice = adb_chk:integrityCheck()
            adb_chk:close()
            if not aic then
                return fail("STORAGE_CORRUPT", "v2 帳號資料庫完整性檢查失敗：" .. key .. "（" .. tostring(aice and aice.message) .. "）")
            end
        end
        return {status = "already_v2", marker = marker_or_err}
    end
    if not Db.available() then
        return fail("SQLITE_UNAVAILABLE", "SQLite3 不可用，無法升級至 v2 儲存")
    end
    if not PosixIpc.available() or type(lfs.symlinkattributes) ~= "function" then
        return fail("MIGRATION_PRIVACY_UNAVAILABLE", "需要 POSIX 獨占建立與不跟隨符號連結的檔案存取才能安全遷移")
    end

    local ok_root, re = mkdir_p(input_root)
    if not ok_root then return nil, re end
    -- Absolute canonical identities for the root (handles relative DataStorage "." roots).
    local root_real, rerr = PosixIpc.realpath(input_root)
    if not root_real then return fail("MIGRATION_READ_FAILED", "無法解析資料根目錄：" .. tostring(rerr)) end
    local root = ondisk_case(root_real)
    if not root then return fail("MIGRATION_UNSAFE_PATH", "無法確認資料根目錄的真實檔名：" .. tostring(root_real)) end
    run_state.root = root
    run_state.bases = {root}
    if type(opts.koreader_data_dir) == "string" and #opts.koreader_data_dir > 0 then
        local kd, kerr = PosixIpc.realpath(opts.koreader_data_dir)
        if kd then
            run_state.bases[2] = kd
        elseif kerr ~= "ENOENT" then
            return fail("MIGRATION_READ_FAILED", "無法解析 KOReader 資料目錄：" .. tostring(kerr))
        end
    end
    local ci = probe_case_insensitive(root)
    if ci == nil then return fail("DISK_FULL", "無法探測檔案系統大小寫語義") end
    run_state.ci = ci

    -- Canonical secret directories: the literal <root>/credentials and <root>/sessions (even if
    -- absent) plus every case variant / symlink target present at the root top level.
    do
        for name in pairs(SECRET_DIRS) do
            run_state.secret_dirs[#run_state.secret_dirs + 1] = (root .. "/" .. name):lower()
        end
        local names = {}
        local ok_it, it_err = pcall(function()
            for name in lfs.dir(root) do names[#names + 1] = name end
        end)
        if not ok_it then return fail("MIGRATION_READ_FAILED", "無法列出資料根目錄：" .. tostring(it_err)) end
        for _, name in ipairs(names) do
            if SECRET_DIRS[name:lower()] then
                local sraw, serr = PosixIpc.realpath(root .. "/" .. name)
                local sreal = sraw and ondisk_case(sraw)
                if sraw and not sreal then
                    return fail("MIGRATION_UNSAFE_PATH", "無法確認憑據目錄的真實檔名：" .. tostring(sraw))
                end
                if sreal then
                    run_state.secret_dirs[#run_state.secret_dirs + 1] = sreal:lower()
                    -- Refuse any symlink beneath a secret directory (a linked current.json would
                    -- otherwise expose its target elsewhere under the root to the backup walk).
                    local ok_sw, swe = walk_files_nofollow(sreal, "", nil, {})
                    if not ok_sw then return nil, swe end
                elseif serr ~= "ENOENT" then -- ENOENT = dangling link: nothing to protect
                    return fail("MIGRATION_READ_FAILED", "無法解析憑據目錄：" .. name .. "（" .. tostring(serr) .. "）")
                end
            end
        end
    end

    local walked = {}
    local ok_walk, walk_err = walk_files_nofollow(root, "", SKIP_TOP, walked)
    if not ok_walk then return nil, walk_err end
    -- Canonical secret exclusion BEFORE discovery/copy (e.g. `sessions` -> <root>/elsewhere).
    local v1_files = {}
    for _, item in ipairs(walked) do
        if not is_secret_real(item.full) then v1_files[#v1_files + 1] = item end
    end

    local v2_dir = root .. "/v2"
    -- A pre-existing, unactivated v2 tree is never deleted: it is retired under a unique name.
    local function retire_existing_v2()
        if symlink_mode(v2_dir) == nil then return true end
        temp_seq = temp_seq + 1
        local retired = string.format("%s/v2.old-%d-%d-%s", root, clock(), temp_seq, rand_hex(4) or "0")
        if not os.rename(v2_dir, retired) then
            return fail("STORAGE_WRITE", "無法保留先前未啟用的 v2 目錄")
        end
        return retired
    end
    if #v1_files == 0 then
        -- Fresh clean install (no v1 artifacts on disk).
        local stage_v2, se = make_stage_dir(root, clock)
        if not stage_v2 then return nil, se end
        run_state.stage_dir = stage_v2
        local gdb, ge = GlobalDB.open(stage_v2 .. "/global.sqlite3", {journal_mode = journal_mode, clock = clock})
        if not gdb then return nil, ge end
        run_state.handles[#run_state.handles + 1] = gdb
        local ic_ok, ic_err = gdb:integrityCheck()
        gdb:close()
        if not ic_ok then return nil, ic_err end
        local ok_ss, sse = sync_dir(stage_v2, sync_api)
        if not ok_ss then return nil, sse end
        local ok_rt, rte = retire_existing_v2()
        if not ok_rt then return nil, rte end
        if not os.rename(stage_v2, v2_dir) then
            return fail("STORAGE_WRITE", "無法啟用初始 v2 目錄")
        end
        run_state.stage_dir = nil
        -- The v2 rename must be durable BEFORE the activation marker can become visible.
        local ok_sr, sre = sync_dir(root, sync_api)
        if not ok_sr then return nil, sre end
        local marker = {
            schema_version = V2_VERSION,
            active_version = V2_VERSION,
            fresh_install = true,
            migrated_at = clock(),
            account_count = 0,
        }
        local ok_m, me = write_atomic_json(root .. "/" .. ACTIVE_MARKER, marker, sync_api, true, nil, MARKER_MAX_BYTES)
        if not ok_m then return nil, me end
        return {status = "fresh_v2", marker = marker}
    end

    -- Walker identities (in-root files are already covered by the root backup).
    local walker_by_id = {}
    for _, item in ipairs(v1_files) do
        item.id = identity_key(item.full) -- canonical: canonical root + no-follow walk
        if not item.id then return fail("MIGRATION_UNSAFE_PATH", "無法確認檔案的真實檔名：" .. item.full) end
        walker_by_id[item.id] = item
    end

    -- Accounts are derived from the successful walk, using the filesystem's case semantics.
    -- The LOGICAL account key is what v1 opens: on a case-insensitive root a restored
    -- "ACCT-<HEX>" directory is the lowercase generated key "acct-<hex>".
    local accounts, account_dir_spelling, account_src = {}, {}, {}
    for _, item in ipairs(v1_files) do
        local c1, c2 = item.rel:match("^([^/]+)/([^/]+)/")
        if c1 and fold(c1) == "accounts" then
            local key = (ci and c2:lower():match("^acct%-%x+$")) and c2:lower() or c2
            if not account_dir_spelling[key] then
                account_dir_spelling[key] = c1
                account_src[key] = c2
                accounts[#accounts + 1] = key
            end
        end
    end
    table.sort(accounts)

    -- Pre-scan: discover every referenced EPUB by IDENTITY (with all registered spellings) and fail
    -- fast on missing EPUBs, unsafe paths, malformed indexes, or unsupported schema_version.
    local epubs_by_id, all_epubs = {}, {}
    local function register_epub(ep, must_exist)
        if type(ep) ~= "string" or #ep == 0 then return true end
        local r, why, msg = resolve(ep)
        if not r then
            if why == "missing" then
                if must_exist then
                    return fail("MIGRATION_MISSING_EPUB", "已登記的離線 EPUB 缺失：" .. tostring(ep))
                end
                return true
            end
            return fail("MIGRATION_READ_FAILED", "無法解析 EPUB：" .. tostring(ep) .. "（" .. tostring(msg) .. "）")
        end
        if r.mode ~= "file" then
            if must_exist then
                return fail("MIGRATION_MISSING_EPUB", "已登記的離線 EPUB 不是一般檔案：" .. tostring(ep))
            end
            return true
        end
        if is_secret_real(r.real) then
            return fail("MIGRATION_UNSAFE_PATH", "EPUB 路徑指向憑據目錄：" .. tostring(ep))
        end
        if is_managed_real(r.real) then
            return fail("MIGRATION_UNSAFE_PATH", "EPUB 位於遷移管理目錄（v2/備份）中：" .. tostring(ep))
        end
        local e = epubs_by_id[r.id]
        if not e then
            e = {id = r.id, real = r.real, spellings = {}, seen = {}, walker = walker_by_id[r.id]}
            epubs_by_id[r.id] = e
            all_epubs[#all_epubs + 1] = e
        end
        if not e.seen[ep] then
            e.seen[ep] = true
            e.spellings[#e.spellings + 1] = ep
        end
        return true
    end

    local function prescan_store_key(base_dir, key)
        local p = base_dir .. "/" .. key .. ".json"
        local b = p .. ".bak"
        local pv, pr = read_v1_envelope_file(p)
        if pr == "ok" then return pv end
        if pr == "schema" then return fail("SCHEMA_UNSUPPORTED", "快照版本高於支援：" .. p) end
        if pr == "error" then return fail("MIGRATION_READ_FAILED", "無法安全讀取快照：" .. p) end
        local bv, br = read_v1_envelope_file(b)
        if br == "ok" then return bv end
        if br == "schema" then return fail("SCHEMA_UNSUPPORTED", "備份快照版本高於支援：" .. b) end
        if br == "error" then return fail("MIGRATION_READ_FAILED", "無法安全讀取備份快照：" .. b) end
        if pr == "missing" and br == "missing" then return nil end
        return fail("STORAGE_CORRUPT", "快照損壞：" .. p)
    end

    for _, acct in ipairs(accounts) do
        local aroot = root .. "/" .. account_dir_spelling[acct] .. "/" .. account_src[acct]
        local pubs, pe = prescan_store_key(aroot, "publications/index")
        if pe then return nil, pe end
        local ok_vp, vpe = validate_publications(pubs, acct)
        if not ok_vp then return nil, vpe end
        for _, pub in ipairs(pubs or {}) do
            local ok_e, ee = register_epub(pub.epub_path, true)
            if not ok_e then return nil, ee end
        end
        local jobs, je = prescan_store_key(aroot, "jobs/index")
        if je then return nil, je end
        local ok_vj, vje = validate_jobs(jobs, acct)
        if not ok_vj then return nil, vje end
        for _, job in ipairs(jobs or {}) do
            -- Only an OWNED job's result is followed; unowned jobs are quarantined as records only.
            if job.publication and job.account_key == acct then
                local ok_e, ee = register_epub(job.publication.epub_path, true)
                if not ok_e then return nil, ee end
            end
        end
        -- Unregistered / .recovered-*.epub files in publications/ (from the walk).
        local pprefix = fold("accounts/" .. acct .. "/publications/")
        for _, item in ipairs(v1_files) do
            local frel = fold(item.rel)
            if frel:sub(1, #pprefix) == pprefix and not frel:sub(#pprefix + 1):find("/", 1, true)
                and frel:match("%.epub$") then
                local ok_e, ee = register_epub(item.full, false)
                if not ok_e then return nil, ee end
            end
        end
    end

    -- Discover ALL KOReader sidecars for every EPUB (every spelling + canonical path).
    local sdr_files, sdr_seen = {}, {}
    for _, e in ipairs(all_epubs) do
        local ok_sc, sce = collect_sdr_files(e, run_state.bases[2], sdr_seen, sdr_files)
        if not ok_sc then return nil, sce end
    end

    -- Step 2: Exclusive 0700 backup with collision-free blob IDs & streaming SHA-256 verification.
    backup_seq = backup_seq + 1
    local backup_dir
    for attempt = 1, 16 do
        local cand = string.format("%s/v1-backup-%d-%d-%d", root, clock(), backup_seq, attempt)
        if PosixIpc.mkdirPrivateExclusive(cand) then backup_dir = cand; break end
    end
    if not backup_dir then
        return fail("DISK_FULL", "無法獨占建立私有 v1 備份目錄")
    end
    run_state.backup_dir = backup_dir
    local blobs_dir = backup_dir .. "/blobs"
    if not PosixIpc.mkdirPrivateExclusive(blobs_dir) then
        return fail("DISK_FULL", "無法建立私有備份物件目錄")
    end
    -- Effective permission bits are RECORDED, not assumed: on vfat they are synthesized and cannot
    -- be enforced, so secrets are excluded and the remaining data has its live source's exposure.
    local effective_perms = lfs.attributes(backup_dir, "permissions")

    local blob_seq = 0
    local function next_blob_name()
        blob_seq = blob_seq + 1
        return string.format("obj-%06d.bin", blob_seq)
    end

    local manifest = {
        schema_version = 1,
        created_at = clock(),
        root = root,
        case_insensitive = ci,
        files = {},
        external_epubs = {},
        sdr_sidecars = {},
        excluded_secrets = {"credentials", "sessions"},
        effective_permissions = effective_perms,
        private_permissions_enforced = effective_perms == "rwx------",
    }
    local blob_by_rel = {}   -- folded logical rel -> {blob_path, size, sha256}
    local backed_by_id = {}  -- file identity -> {size, sha256}

    for _, item in ipairs(v1_files) do
        local bname = next_blob_name()
        local bpath = blobs_dir .. "/" .. bname
        local rec, ce = stream_copy_and_verify(item.full, bpath, sync_api)
        if not rec then return nil, ce end
        manifest.files[#manifest.files + 1] = {rel = item.rel, blob = "blobs/" .. bname, size = rec.size, sha256 = rec.sha256}
        local key = fold(item.rel)
        if blob_by_rel[key] then
            return fail("MIGRATION_UNSAFE_PATH", "v1 路徑大小寫衝突：" .. item.rel)
        end
        blob_by_rel[key] = {blob_path = bpath, size = rec.size, sha256 = rec.sha256}
        backed_by_id[item.id] = {size = rec.size, sha256 = rec.sha256}
    end
    for _, e in ipairs(all_epubs) do
        if not e.walker then
            local bname = next_blob_name()
            local bpath = blobs_dir .. "/" .. bname
            local rec, ce = stream_copy_and_verify(e.real, bpath, sync_api)
            if not rec then return nil, ce end
            manifest.external_epubs[#manifest.external_epubs + 1] = {path = e.real, spellings = e.spellings,
                blob = "blobs/" .. bname, size = rec.size, sha256 = rec.sha256}
            backed_by_id[e.id] = {size = rec.size, sha256 = rec.sha256}
        end
    end
    for _, sf in ipairs(sdr_files) do
        local bname = next_blob_name()
        local bpath = blobs_dir .. "/" .. bname
        local rec, ce = stream_copy_and_verify(sf, bpath, sync_api)
        if not rec then return nil, ce end
        manifest.sdr_sidecars[#manifest.sdr_sidecars + 1] = {path = sf, blob = "blobs/" .. bname, size = rec.size, sha256 = rec.sha256}
    end

    local ok_sb, sbe = sync_dir(blobs_dir, sync_api)
    if not ok_sb then return nil, sbe end
    local ok_man, me_man = write_atomic_json(backup_dir .. "/manifest.json", manifest, sync_api, false)
    if not ok_man then return nil, me_man end

    -- Step 3: Build a fresh staging v2 directory strictly from the verified backup snapshot.
    local stage_v2, stage_err = make_stage_dir(root, clock)
    if not stage_v2 then return nil, stage_err end
    run_state.stage_dir = stage_v2

    local gdb, ge = GlobalDB.open(stage_v2 .. "/global.sqlite3", {journal_mode = journal_mode, clock = clock})
    if not gdb then return nil, ge end
    run_state.handles[#run_state.handles + 1] = gdb

    local expected_global = {prefs = 0, legacy_seen = 0, cover_urls = 0, anon_search = 0, anon_cache = 0}
    local global_skipped = {}

    local function import_global_snapshot(rel_key, apply_fn)
        local val, sel_rel, sel_hash = read_v1_from_backup(blob_by_rel, fold(rel_key))
        if val == nil and sel_rel ~= nil then return nil, sel_rel end
        if val == nil then return true end
        return gdb.db:transaction(function()
            local ok_a, ae = apply_fn(val)
            if not ok_a then return nil, ae end
            return gdb:recordImport("global", sel_rel, sel_hash, "imported")
        end)
    end

    local ok_g, gerr
    ok_g, gerr = import_global_snapshot("ui/preferences", function(prefs)
        if not is_record(prefs) then return fail("STORAGE_CORRUPT", "ui/preferences 格式錯誤") end
        for k, v in pairs(prefs) do
            local ok_p, pe = gdb:setPreference(k, v)
            if not ok_p then return nil, pe end
            expected_global.prefs = expected_global.prefs + 1
        end
        return true
    end)
    if not ok_g then return nil, gerr end

    ok_g, gerr = import_global_snapshot("ui/seen-updates", function(seen)
        if not is_record(seen) then return fail("STORAGE_CORRUPT", "ui/seen-updates 格式錯誤") end
        for bid, marker in pairs(seen) do
            local ok_s, se = gdb:setLegacySeenUpdate(bid, marker)
            if not ok_s then return nil, se end
            expected_global.legacy_seen = expected_global.legacy_seen + 1
        end
        return true
    end)
    if not ok_g then return nil, gerr end

    ok_g, gerr = import_global_snapshot("cache/cover-urls", function(urls)
        if not is_record(urls) then return fail("STORAGE_CORRUPT", "cache/cover-urls 格式錯誤") end
        for bid, url in pairs(urls) do
            if type(url) == "string" and #url > 0 then
                local ok_u, ue = gdb:setCoverUrl(bid, url)
                if not ok_u then return nil, ue end
                expected_global.cover_urls = expected_global.cover_urls + 1
            end
        end
        return true
    end)
    if not ok_g then return nil, gerr end

    ok_g, gerr = import_global_snapshot("search/recent", function(list)
        local ok_l, le = validate_search_list(list, "search/recent")
        if not ok_l then return nil, le end
        local seen_q = {}
        for _, q in ipairs(list) do
            if #q > 0 and not seen_q[q] then
                seen_q[q] = true
                expected_global.anon_search = expected_global.anon_search + 1
            end
        end
        return gdb:setAnonSearchHistory(list)
    end)
    if not ok_g then return nil, gerr end

    -- Page caches are disposable: a verified-but-invalid envelope or a non-table page value (v1
    -- requires a table) is skipped and REPORTED. Digest mismatch, I/O and schema errors stay fatal.
    for _, kind in ipairs({"home", "list", "detail", "search"}) do
        for _, stem in ipairs(list_backup_keys(blob_by_rel, fold("cache/" .. kind .. "/"))) do
            local rel_key = "cache/" .. kind .. "/" .. stem
            local entry, sel_rel, sel_hash = read_v1_from_backup(blob_by_rel, fold(rel_key))
            if entry == nil and sel_rel ~= nil then
                if sel_rel.code ~= "STORAGE_CORRUPT" then return nil, sel_rel end
                global_skipped[#global_skipped + 1] = {kind = "cache_invalid", rel = rel_key}
            elseif is_record(entry) and is_record(entry.value) then
                ok_g, gerr = gdb.db:transaction(function()
                    local ts = tonumber(entry.fetched_at) or tonumber(entry.cached_at) or clock()
                    local ok_c, ce = gdb:putAnonCache(rel_key, kind, entry.value, ts)
                    if not ok_c then return nil, ce end
                    return gdb:recordImport("global", sel_rel, sel_hash, "imported")
                end)
                if not ok_g then return nil, gerr end
                expected_global.anon_cache = expected_global.anon_cache + 1
            elseif entry ~= nil then
                global_skipped[#global_skipped + 1] = {kind = "cache_invalid", rel = rel_key}
            end
        end
    end

    -- Step 4: Independent multi-account migration from the verified backup snapshot.
    local verified_accounts = {}
    local all_verified_epubs, verified_seen = {}, {}
    local migration_ts = clock() -- single timestamp: ordinal-derived created_at values

    for _, acct in ipairs(accounts) do
        local aprefix = fold("accounts/" .. acct .. "/")
        local adb_path = stage_v2 .. "/accounts/" .. acct .. "/account.sqlite3"
        local adb, ae = AccountDB.open(adb_path, {journal_mode = journal_mode, account_key = acct, clock = clock})
        if not adb then return nil, ae end
        run_state.handles[#run_state.handles + 1] = adb

        local ok_reg, reg_e = gdb:registerAccount(acct, nil, "esj")
        if not ok_reg then return nil, reg_e end

        local exp = {renditions = 0, orphans = 0, jobs = 0, chapters = 0, progress = 0, outbox = 0, sync_base = 0}
        local registered = {}  -- epub identity -> rend_id
        local rend_by_spelling = {} -- every registered path spelling -> rend_id
        local rend_book = {}   -- rend_id -> book_id
        local pub_meta = {}    -- epub identity -> {book_id, revision, sig} of the imported record
        local pinned_ids = {}
        local quarantined = {}
        local function quarantine(kind, rel, digest, detail)
            quarantined[#quarantined + 1] = {kind = kind, rel = rel, detail = detail}
            return gdb:recordImport(acct, rel, digest or "", "quarantined_owner")
        end

        local pubs_val, pubs_rel, pubs_hash = read_v1_from_backup(blob_by_rel, aprefix .. "publications/index")
        if pubs_val == nil and pubs_rel ~= nil then return nil, pubs_rel end
        local jobs_val, jobs_rel, jobs_hash = read_v1_from_backup(blob_by_rel, aprefix .. "jobs/index")
        if jobs_val == nil and jobs_rel ~= nil then return nil, jobs_rel end
        local ok_vp, vpe = validate_publications(pubs_val, acct)
        if not ok_vp then return nil, vpe end
        local ok_vj, vje = validate_jobs(jobs_val, acct)
        if not ok_vj then return nil, vje end

        local function identity_of(ep)
            local r, why, msg = resolve(ep)
            if not r then
                return fail(why == "missing" and "MIGRATION_MISSING_EPUB" or "MIGRATION_READ_FAILED",
                    "無法解析 EPUB：" .. tostring(ep) .. "（" .. tostring(msg or why) .. "）")
            end
            return r
        end

        -- Owned jobs pin their result EPUB; job-only publications are registered too.
        local job_only = {}
        for _, job in ipairs(jobs_val or {}) do
            if job.account_key == acct and job.publication then
                local r, re2 = identity_of(job.publication.epub_path)
                if not r then return nil, re2 end
                pinned_ids[r.id] = true
                job_only[#job_only + 1] = job.publication
            end
        end

        -- Expected rendition count derived independently from the validated source records.
        local source_ids, source_count = {}, 0
        for _, pub in ipairs(pubs_val or {}) do
            local r, re2 = identity_of(pub.epub_path)
            if not r then return nil, re2 end
            if not source_ids[r.id] then source_ids[r.id] = true; source_count = source_count + 1 end
        end
        for _, jp in ipairs(job_only) do
            local r, re2 = identity_of(jp.epub_path)
            if not r then return nil, re2 end
            if not source_ids[r.id] then source_ids[r.id] = true; source_count = source_count + 1 end
        end
        exp.renditions = source_count

        -- Several records may name the SAME EPUB (canonical identity). Identical records dedupe;
        -- any disagreement in book, revision or spine aborts. A job's pointer-only reference is
        -- compared only on the fields it actually supplies.
        local function import_pub_record(pub, fallback_idx, pointer_only, order_ts)
            local ep = pub.epub_path
            local r, re2 = identity_of(ep)
            if not r then return nil, re2 end
            local meta = pub_meta[r.id]
            if meta then
                rend_by_spelling[ep] = registered[r.id]
                local function check(supplied, mine, theirs, what)
                    if (supplied ~= nil or not pointer_only) and mine ~= theirs then
                        return fail("STORAGE_CORRUPT", "同一 EPUB 的出版物紀錄互相矛盾（" .. what .. "）：" .. tostring(ep))
                    end
                    return true
                end
                local ok_c, ce = check(pub.book_id, id_str(pub.book_id) or "", meta.book_id, "book_id")
                if not ok_c then return nil, ce end
                ok_c, ce = check(pub.revision, tostring(pub.revision or ""), meta.revision, "revision")
                if not ok_c then return nil, ce end
                ok_c, ce = check(pub.entries, spine_sig(pub.entries), meta.sig, "spine")
                if not ok_c then return nil, ce end
                return true
            end
            pub_meta[r.id] = {book_id = id_str(pub.book_id) or "", revision = tostring(pub.revision or ""),
                sig = spine_sig(pub.entries)}
            local bref = backed_by_id[r.id]
            if not bref then
                return fail("MIGRATION_MISSING_EPUB", "備份清單中找不到已登記 EPUB：" .. tostring(ep))
            end
            local rend_id = "v1:" .. Hash.sha256(ep)
            registered[r.id] = rend_id
            rend_by_spelling[ep] = rend_id
            rend_book[rend_id] = id_str(pub.book_id) or ""
            if not verified_seen[r.id] then
                verified_seen[r.id] = true
                all_verified_epubs[#all_verified_epubs + 1] = {path = r.real, sha256 = bref.sha256, size = bref.size}
            end
            local entries = pub.entries or {}
            local is_multi = #entries > 1
            local pub_id = string.format("esj:%s:v1:%s", tostring(pub.book_id or fallback_idx), Hash.sha256(ep):sub(1, 16))
            return adb:upsertPublication({
                pub_id = pub_id,
                source_id = "esj",
                book_id = tostring(pub.book_id or ""),
                kind = is_multi and "custom_selection" or "online_chapter",
                pinned = is_multi or pinned_ids[r.id] == true,
                active_rend_id = rend_id,
                updated_at = pub.updated_at or clock(),
            }, {
                rend_id = rend_id,
                revision = tostring(pub.revision or bref.sha256),
                epub_path = ep, -- the ORIGINAL spelling is kept for KOReader sidecar lookups
                epub_sha256 = bref.sha256,
                epub_size = bref.size,
                title = tostring(pub.title or pub.book_title or pub.book_id or "ESJ"),
                book_title = pub.book_title,
                author = pub.author,
                source_url = pub.source_url,
                builder_version = 1,
                archived = false,
                -- v1 records carry no created_at and the index is newest-first: derive a stable
                -- order from the source ordinal so a newer revision never sorts behind an older one.
                created_at = tonumber(pub.created_at) or order_ts,
            }, entries)
        end

        -- 4A. Publications (index first, then owned job-only results).
        local n_pubs = pubs_val and #pubs_val or 0
        if pubs_val ~= nil then
            for idx, pub in ipairs(pubs_val) do
                local ok_p, pe = import_pub_record(pub, idx, false, migration_ts - idx)
                if not ok_p then return nil, pe end
            end
            local ok_l, le = gdb:recordImport(acct, pubs_rel, pubs_hash, "imported")
            if not ok_l then return nil, le end
        end
        for k, jp in ipairs(job_only) do
            local ok_jp, jpe = import_pub_record(jp, "job", true, migration_ts - n_pubs - k)
            if not ok_jp then return nil, jpe end
        end

        -- 4B. Download jobs (attempts[ck] and retryable/password states preserved; unowned quarantined).
        if jobs_val ~= nil then
            for _, job in ipairs(jobs_val) do
                if job.account_key ~= acct then
                    local ok_q, qe = quarantine("job", jobs_rel .. "#" .. job.job_id, jobs_hash,
                        "owner=" .. tostring(job.account_key))
                    if not ok_q then return nil, qe end
                else
                    local items = {}
                    local completed_map = is_record(job.completed) and job.completed or {}
                    local failed_map = is_record(job.failed) and job.failed or {}
                    local attempts_map = is_record(job.attempts) and job.attempts or {}
                    local job_state = type(job.state) == "string" and job.state or "QUEUED"
                    -- v1 resumes an unfinished job by re-checking Reading:cached() for every
                    -- completed chapter and refetching when the cache is gone or invalid. An item is
                    -- therefore DONE only if that same check still passes AND matches the pin.
                    local function v1_cache_valid(ck, pinned)
                        if type(pinned) ~= "string" then return false end
                        local rec = read_v1_from_backup(blob_by_rel, aprefix .. fold(Reading.cacheKey(nil, job.book_id, ck)))
                        if not is_record(rec) or rec.completeness ~= "complete" or type(rec.path) ~= "string"
                            or rec.content_revision ~= pinned
                            or (rec.assets ~= nil and not is_list(rec.assets)) then
                            return false
                        end
                        -- Only REGULAR files are digested (lstat): a device or link never blocks or validates.
                        local ok_v, valid = pcall(function()
                            if not file_exists(rec.path) or Epub.fileDigest(rec.path) ~= rec.content_revision then return false end
                            for _, a in ipairs(rec.assets or {}) do
                                if not is_record(a) or type(a.path) ~= "string" or not file_exists(a.path)
                                    or Epub.fileDigest(a.path) ~= a.content_revision then
                                    return false
                                end
                            end
                            return true
                        end)
                        return ok_v and valid == true
                    end
                    for idx, ch in ipairs(job.selected_chapters or {}) do
                        local ck = ch.chapter_key
                        local st = "PENDING"
                        -- v1 keeps a stale completed[ck] when a refetch FAILS (success clears failed[ck]),
                        -- so a recorded failure takes precedence over an older completion.
                        if failed_map[ck] then
                            local fcode = tostring(failed_map[ck])
                            if RUNNABLE_JOB_STATES[job_state] then
                                -- An explicitly (re)queued job retries every failed chapter on its next
                                -- step in v1 (Download:resume keeps failed[ck]); it must stay PENDING.
                                st = "PENDING"
                            elseif fcode == "PASSWORD_REQUIRED" or fcode == "PASSWORD_REJECTED" or job_state == "WAITING_PASSWORD" then
                                st = "WAITING_PASSWORD"
                            elseif job_state == "RETRY_WAIT" or job_state == "PAUSED" or job_state == "BLOCKED"
                                or fcode == "TIMEOUT" or fcode == "NETWORK_OFFLINE" or fcode == "RATE_LIMITED" or fcode == "SERVER_ERROR" then
                                st = "RETRY_WAIT"
                            else
                                st = "FAILED"
                            end
                        elseif completed_map[ck] then
                            if job_state == "READY" or v1_cache_valid(ck, completed_map[ck]) then
                                st = "DONE"
                            end -- else PENDING without a pin: v1 would refetch it on resume
                        end
                        items[idx] = {
                            ordinal = idx,
                            chapter_key = ck,
                            title = ch.title or ck,
                            source_url = ch.source_url,
                            state = st,
                            pinned_revision = (st == "DONE" and type(completed_map[ck]) == "string") and completed_map[ck] or nil,
                            attempts = tonumber(attempts_map[ck]) or 0,
                            last_error = type(failed_map[ck]) == "string" and failed_map[ck] or nil,
                        }
                    end
                    local raw_book = id_str(job.book_id) or (is_record(job.book) and id_str(job.book.book_id)) or nil
                    local eff_book = raw_book or "unknown"
                    local res_rend_id
                    if job.publication then
                        if raw_book == nil then
                            return fail("STORAGE_CORRUPT", "下載任務有結果 EPUB 卻缺少作品識別：" .. tostring(job.job_id))
                        end
                        -- Reuse the mapping established during import (no second, error-swallowing resolve).
                        res_rend_id = rend_by_spelling[job.publication.epub_path]
                        if not res_rend_id then
                            return fail("MIGRATION_VERIFY_FAILED", "下載任務的結果 EPUB 未登記：" .. tostring(job.job_id))
                        end
                        if rend_book[res_rend_id] ~= eff_book then
                            return fail("STORAGE_CORRUPT", "下載任務與其結果 EPUB 屬於不同作品：" .. tostring(job.job_id))
                        end
                    end
                    local j_ok, j_err = adb:upsertDownloadJob({
                        job_id = job.job_id,
                        book_id = eff_book,
                        book = is_record(job.book) and job.book or {},
                        pub_kind = #(job.selected_chapters or {}) > 1 and "custom_selection" or "online_chapter",
                        dedup_id = job.dedup_id or job.job_id,
                        catalog_revision = job.catalog_revision,
                        refresh = job.refresh == true,
                        refresh_gen = tonumber(job.refresh_generation) or 0,
                        state = job_state,
                        image_policy = job.image_policy or "all",
                        last_error = job.last_error,
                        retry_at = tonumber(job.retry_at),
                        result_rend_id = res_rend_id,
                        created_at = tonumber(job.created_at) or clock(),
                        updated_at = tonumber(job.updated_at) or clock(),
                    }, items)
                    if not j_ok then return nil, j_err end
                    exp.jobs = exp.jobs + 1
                end
            end
            local ok_l, le = gdb:recordImport(acct, jobs_rel, jobs_hash, "imported")
            if not ok_l then return nil, le end
        end

        -- 4C. Orphan / .recovered-*.epub files in publications/ (from the walk, by identity).
        local pprefix = aprefix .. "publications/"
        for _, item in ipairs(v1_files) do
            local frel = fold(item.rel)
            if frel:sub(1, #pprefix) == pprefix and not frel:sub(#pprefix + 1):find("/", 1, true)
                and frel:match("%.epub$") and not registered[item.id] then
                local bref = backed_by_id[item.id]
                local ok_o, oe = adb:recordOrphanPublication(item.full, bref.sha256, bref.size)
                if not ok_o then return nil, oe end
                if not verified_seen[item.id] then
                    verified_seen[item.id] = true
                    all_verified_epubs[#all_verified_epubs + 1] = {path = item.full, sha256 = bref.sha256, size = bref.size}
                end
                exp.orphans = exp.orphans + 1
            end
        end

        -- 4D. Progress (independent of publications; required fields enforced; never mutates input).
        for _, stem in ipairs(list_backup_keys(blob_by_rel, aprefix .. "progress/")) do
            local prog, sel_rel, sel_hash = read_v1_from_backup(blob_by_rel, aprefix .. "progress/" .. stem)
            if prog == nil and sel_rel ~= nil then return nil, sel_rel end
            if not is_record(prog) or type(prog.chapter_key) ~= "string" or #prog.chapter_key == 0 then
                return fail("STORAGE_CORRUPT", "progress 紀錄缺少必要 chapter_key：" .. tostring(stem))
            end
            local rec = shallow_copy(prog)
            rec.book_id = tostring(rec.book_id or stem)
            local ok_pr, pr_e = adb:saveProgress(rec)
            if not ok_pr then return nil, pr_e end
            local ok_l, le = gdb:recordImport(acct, sel_rel, sel_hash, "imported")
            if not ok_l then return nil, le end
            exp.progress = exp.progress + 1
        end

        -- 4E. Outbox: imported only for its recorded owner; NEVER synthesized from progress.
        for _, stem in ipairs(list_backup_keys(blob_by_rel, aprefix .. "outbox/")) do
            local ob, sel_rel, sel_hash = read_v1_from_backup(blob_by_rel, aprefix .. "outbox/" .. stem)
            if ob == nil and sel_rel ~= nil then return nil, sel_rel end
            if not is_record(ob) or type(ob.event_id) ~= "string" or type(ob.chapter_key) ~= "string" then
                return fail("STORAGE_CORRUPT", "outbox 紀錄缺少必要欄位：" .. tostring(stem))
            end
            if ob.account_key ~= acct then
                local ok_q, qe = quarantine("outbox", sel_rel, sel_hash, "owner=" .. tostring(ob.account_key))
                if not ok_q then return nil, qe end
            else
                local rec = shallow_copy(ob)
                rec.book_id = tostring(rec.book_id or stem)
                local ok_ob, ob_e = adb:saveOutbox(rec)
                if not ok_ob then return nil, ob_e end
                local ok_l, le = gdb:recordImport(acct, sel_rel, sel_hash, "imported")
                if not ok_l then return nil, le end
                exp.outbox = exp.outbox + 1
            end
        end

        -- 4F. Sync base.
        for _, stem in ipairs(list_backup_keys(blob_by_rel, aprefix .. "sync-base/")) do
            local sb, sel_rel, sel_hash = read_v1_from_backup(blob_by_rel, aprefix .. "sync-base/" .. stem)
            if sb == nil and sel_rel ~= nil then return nil, sel_rel end
            if not is_record(sb) then
                return fail("STORAGE_CORRUPT", "sync-base 紀錄損壞：" .. tostring(stem))
            end
            local rec = shallow_copy(sb)
            rec.book_id = tostring(rec.book_id or stem)
            local ok_sb2, sb_e = adb:saveSyncBase(rec)
            if not ok_sb2 then return nil, sb_e end
            local ok_l, le = gdb:recordImport(acct, sel_rel, sel_hash, "imported")
            if not ok_l then return nil, le end
            exp.sync_base = exp.sync_base + 1
        end

        -- 4G. Cached chapter metadata (real v1 field `path`, or `xhtml_path`).
        local books_prefix = aprefix .. "books/"
        local chapter_keys, seen_ch = {}, {}
        for rel in pairs(blob_by_rel) do
            if rel:sub(1, #books_prefix) == books_prefix then
                local tail = rel:sub(#books_prefix + 1)
                local bid, stem = tail:match("^([^/]+)/chapters/(.+)%.json$")
                if not bid then bid, stem = tail:match("^([^/]+)/chapters/(.+)%.json%.bak$") end
                if bid and stem and not seen_ch[bid .. "\0" .. stem] then
                    seen_ch[bid .. "\0" .. stem] = true
                    chapter_keys[#chapter_keys + 1] = {bid = bid, stem = stem}
                end
            end
        end
        table.sort(chapter_keys, function(a, b) return (a.bid .. "/" .. a.stem) < (b.bid .. "/" .. b.stem) end)
        for _, item in ipairs(chapter_keys) do
            local ch, sel_rel, sel_hash = read_v1_from_backup(blob_by_rel, books_prefix .. item.bid .. "/chapters/" .. item.stem)
            if ch == nil and sel_rel ~= nil then return nil, sel_rel end
            local xhtml_path = is_record(ch) and (ch.path or ch.xhtml_path) or nil
            if not is_record(ch) or type(ch.chapter_key) ~= "string" or type(xhtml_path) ~= "string" or #xhtml_path == 0 then
                return fail("STORAGE_CORRUPT", "章節快取紀錄缺少 path/chapter_key：" .. item.stem)
            end
            local ok_c, ce = adb:upsertChapterBlob({
                book_id = tostring(ch.book_id or item.bid),
                chapter_key = ch.chapter_key,
                content_revision = tostring(ch.content_revision or ""),
                title = ch.title or ch.chapter_key,
                source_url = ch.source_url,
                xhtml_path = xhtml_path,
                assets = is_list(ch.assets) and ch.assets or {},
                -- A malformed asset list can never be presented as a complete, asset-free entry.
                completeness = (ch.assets ~= nil and not is_list(ch.assets)) and "incomplete"
                    -- v1 trusts a cache only with an explicit "complete"; never promote a missing value.
                    or (type(ch.completeness) == "string" and ch.completeness or "incomplete"),
                updated_at = tonumber(ch.updated_at) or clock(),
            })
            if not ok_c then return nil, ce end
            local ok_l, le = gdb:recordImport(acct, sel_rel, sel_hash, "imported")
            if not ok_l then return nil, le end
            exp.chapters = exp.chapters + 1
        end

        -- 4H. Account search history (validated list) & page caches (disposable; invalid -> reported).
        local sh, sh_rel, sh_hash = read_v1_from_backup(blob_by_rel, aprefix .. "search/recent")
        if sh == nil and sh_rel ~= nil then return nil, sh_rel end
        if sh ~= nil then
            local ok_vs, vse = validate_search_list(sh, "accounts/" .. acct .. "/search/recent")
            if not ok_vs then return nil, vse end
            local ok_sh, sh_e = adb:setSearchHistory(sh)
            if not ok_sh then return nil, sh_e end
            local ok_l, le = gdb:recordImport(acct, sh_rel, sh_hash, "imported")
            if not ok_l then return nil, le end
        end
        for _, kind in ipairs({"detail", "home", "favorites", "history", "list", "search"}) do
            for _, stem in ipairs(list_backup_keys(blob_by_rel, aprefix .. "cache/" .. kind .. "/")) do
                local ck = "cache/" .. kind .. "/" .. stem
                local entry, sel_rel, sel_hash = read_v1_from_backup(blob_by_rel, aprefix .. ck)
                if entry == nil and sel_rel ~= nil then
                    if sel_rel.code ~= "STORAGE_CORRUPT" then return nil, sel_rel end
                    quarantined[#quarantined + 1] = {kind = "cache_invalid", rel = ck}
                elseif is_record(entry) and is_record(entry.value) then
                    local bid = kind == "detail" and is_record(entry.value) and entry.value.book_id or nil
                    local ts = tonumber(entry.fetched_at) or tonumber(entry.cached_at) or clock()
                    local ok_pc, pc_e = adb:putCache(ck, kind, entry.value, bid, ts)
                    if not ok_pc then return nil, pc_e end
                    local ok_l, le = gdb:recordImport(acct, sel_rel, sel_hash, "imported")
                    if not ok_l then return nil, le end
                else
                    quarantined[#quarantined + 1] = {kind = "cache_invalid", rel = ck}
                end
            end
        end

        -- Step 5 (per-account): integrity + exact counts across all 7 core tables.
        local ic_ok, ic_err = adb:integrityCheck()
        if not ic_ok then return nil, ic_err end
        local checks = {
            {"SELECT COUNT(*) FROM publication_renditions;", exp.renditions, "renditions"},
            {"SELECT COUNT(*) FROM orphan_publications;", exp.orphans, "orphans"},
            {"SELECT COUNT(*) FROM download_jobs;", exp.jobs, "jobs"},
            {"SELECT COUNT(*) FROM chapter_blobs_meta;", exp.chapters, "chapters"},
            {"SELECT COUNT(*) FROM progress;", exp.progress, "progress"},
            {"SELECT COUNT(*) FROM sync_outbox;", exp.outbox, "outbox"},
            {"SELECT COUNT(*) FROM sync_base;", exp.sync_base, "sync_base"},
        }
        for _, chk in ipairs(checks) do
            local row, rerr2 = adb.db:queryOne(chk[1], {})
            if rerr2 then return nil, rerr2 end
            local actual = row and row[1] or 0
            if actual ~= chk[2] then
                return fail("MIGRATION_VERIFY_FAILED",
                    string.format("帳號 %s 的 %s 數量不符：預期 %d，實際 %d", acct, chk[3], chk[2], actual))
            end
        end

        adb:close()
        local ok_sd, sde = sync_dir(stage_v2 .. "/accounts/" .. acct, sync_api)
        if not ok_sd then return nil, sde end
        verified_accounts[#verified_accounts + 1] = {account_key = acct, counts = exp, quarantined = quarantined}
    end

    -- Step 5 (global): integrity + global table counts.
    local g_ic, g_ic_err = gdb:integrityCheck()
    if not g_ic then return nil, g_ic_err end
    local gchecks = {
        {"SELECT COUNT(*) FROM preferences;", expected_global.prefs, "preferences"},
        {"SELECT COUNT(*) FROM legacy_seen_updates;", expected_global.legacy_seen, "legacy_seen_updates"},
        {"SELECT COUNT(*) FROM cover_urls;", expected_global.cover_urls, "cover_urls"},
        {"SELECT COUNT(*) FROM anon_search_history;", expected_global.anon_search, "anon_search_history"},
        {"SELECT COUNT(*) FROM anon_page_cache;", expected_global.anon_cache, "anon_page_cache"},
    }
    for _, chk in ipairs(gchecks) do
        local row, rerr2 = gdb.db:queryOne(chk[1], {})
        if rerr2 then return nil, rerr2 end
        local actual = row and row[1] or 0
        if actual ~= chk[2] then
            return fail("MIGRATION_VERIFY_FAILED",
                string.format("全域 %s 數量不符：預期 %d，實際 %d", chk[3], chk[2], actual))
        end
    end
    gdb:close()

    if dir_exists(stage_v2 .. "/accounts") then
        local ok_sa, sae = sync_dir(stage_v2 .. "/accounts", sync_api)
        if not ok_sa then return nil, sae end
    end
    local ok_sv, sve = sync_dir(stage_v2, sync_api)
    if not ok_sv then return nil, sve end

    -- Step 5 (EPUB parity): re-verify every legacy EPUB against its Step 2 backup digest.
    for _, ep in ipairs(all_verified_epubs) do
        local cur_hash, cur_size = stream_hash_file(ep.path)
        if not cur_hash or cur_hash ~= ep.sha256 or cur_size ~= ep.size then
            return fail("MIGRATION_VERIFY_FAILED", "舊版 EPUB 於遷移期間變更或毀損（已中止切換）：" .. tostring(ep.path))
        end
    end

    -- Report (full detail) next to the manifest, BEFORE activation.
    local ok_rep, rep_err = write_atomic_json(backup_dir .. "/migration-report.json",
        {schema_version = 1, created_at = clock(), accounts = verified_accounts, global_skipped = global_skipped},
        sync_api, false)
    if not ok_rep then return nil, rep_err end

    -- Step 6: Atomically install verified stage_v2 -> v2, make it durable, then flip the marker.
    local retired_v2, rte = retire_existing_v2()
    if not retired_v2 then return nil, rte end
    if not os.rename(stage_v2, v2_dir) then
        if type(retired_v2) == "string" then os.rename(retired_v2, v2_dir) end
        return fail("STORAGE_WRITE", "無法安裝已驗證的 v2 資料庫目錄")
    end
    run_state.stage_dir = nil
    -- (A retired pre-existing v2 tree is kept, never deleted; it is skipped by later walks.)
    local ok_sr, sre = sync_dir(root, sync_api)
    if not ok_sr then return nil, sre end

    -- The marker is bounded by construction (aggregates only, size-checked against the reader's
    -- 64 KiB limit); details live in migration-report.json and the run result.
    local quarantined_total = #global_skipped
    for _, a in ipairs(verified_accounts) do quarantined_total = quarantined_total + #a.quarantined end
    local marker = {
        schema_version = V2_VERSION,
        active_version = V2_VERSION,
        backup_dir = backup_dir,
        report = "migration-report.json",
        migrated_at = clock(),
        account_count = #verified_accounts,
        quarantined = quarantined_total,
        sdr_sidecars_backed_up = #manifest.sdr_sidecars,
    }
    -- Once the marker is visible the backup it names must survive even a failed trailing fsync.
    local ok_m, me = write_atomic_json(root .. "/" .. ACTIVE_MARKER, marker, sync_api, true,
        function() run_state.backup_dir = nil end, MARKER_MAX_BYTES)
    if not ok_m then return nil, me end

    return {
        status = "migrated",
        backup_dir = backup_dir,
        marker = marker,
        accounts = verified_accounts,
        global_skipped = global_skipped,
    }
end

return Migrator
