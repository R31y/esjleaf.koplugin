return function(t)
    local Packaging = require("esjleaf.domain.packaging")
    local MIB = 1024 * 1024

    t.test("Packaging.limits selects Paperwhite vs Scribe budgets", function()
        local pw = Packaging.limits(512)
        t.eq(pw.max_chapters, 128)
        t.eq(pw.max_xhtml_bytes, 16 * MIB)
        t.eq(pw.max_asset_bytes, 32 * MIB)
        local def = Packaging.limits(nil)
        t.eq(def.max_chapters, 128)
        local scribe = Packaging.limits(1024)
        t.eq(scribe.max_chapters, 256)
        t.eq(scribe.max_xhtml_bytes, 32 * MIB)
        t.eq(scribe.max_asset_bytes, 64 * MIB)
    end)

    t.test("Packaging.volumes groups chapters by volume_id and ignores headings", function()
        local entries = {
            {kind = "volume", title = "卷一"},
            {kind = "chapter", chapter_key = "c1", volume_id = "volume-1", volume_title = "第一卷"},
            {kind = "chapter", chapter_key = "c2", volume_id = "volume-1", volume_title = "第一卷"},
            {kind = "chapter", chapter_key = "c3", volume_id = "volume-2", volume_title = "第二卷"},
            {kind = "chapter", chapter_key = "c4"},
        }
        local vols = Packaging.volumes(entries)
        t.eq(#vols, 3)
        t.eq(vols[1].volume_key, "vol:c1"); t.eq(vols[1].raw_volume_id, "volume-1"); t.eq(vols[1].volume_title, "第一卷"); t.eq(#vols[1].entries, 2)
        t.eq(vols[2].volume_key, "vol:c3"); t.eq(vols[2].raw_volume_id, "volume-2"); t.eq(vols[2].volume_title, "第二卷"); t.eq(#vols[2].entries, 1)
        t.eq(vols[3].volume_key, "default"); t.eq(vols[3].volume_title, "正文"); t.eq(#vols[3].entries, 1)
    end)

    t.test("Packaging.matchDownloadedVolumes matches by chapter overlap even after earlier volume insertion", function()
        -- User originally downloaded Volume 1 (c10, c11) when its HTML positional ID was volume-1.
        local pubs = {
            {kind = "offline_volume", volume_key = "volume-1", archived = false,
                entries = {{chapter_key = "c10"}, {chapter_key = "c11"}}},
        }
        -- Later the author inserts a prologue volume BEFORE Volume 1, shifting HTML IDs!
        local catalog_vols = Packaging.volumes({
            {kind = "chapter", chapter_key = "c01", volume_id = "volume-1", volume_title = "序章卷"},
            {kind = "chapter", chapter_key = "c10", volume_id = "volume-2", volume_title = "第一卷"},
            {kind = "chapter", chapter_key = "c11", volume_id = "volume-2", volume_title = "第一卷"},
            {kind = "chapter", chapter_key = "c12", volume_id = "volume-2", volume_title = "第一卷"},
        })
        local matched = Packaging.matchDownloadedVolumes(pubs, catalog_vols)
        t.eq(#matched, 1, "only the overlapping volume matches, never the newly inserted volume-1")
        t.eq(matched[1].volume_title, "第一卷")
        t.eq(matched[1].volume_key, "volume-1", "preserves the downloaded volume's stored volume_key")
        t.eq(#matched[1].entries, 3)

        -- Boundary shift: old A = c1..c5, author moves c5 into new volume B (c5..c8).
        -- Only A' (c1..c4, overlap 4) inherits A's stored key; B' (overlap 1) must NOT!
        local shift_pubs = {{kind = "offline_volume", volume_key = "vol:A", archived = false,
            entries = {{chapter_key="c1"},{chapter_key="c2"},{chapter_key="c3"},{chapter_key="c4"},{chapter_key="c5"}}}}
        local shift_vols = Packaging.volumes({
            {kind="chapter",chapter_key="c1",volume_id="v1",volume_title="卷A"},
            {kind="chapter",chapter_key="c2",volume_id="v1",volume_title="卷A"},
            {kind="chapter",chapter_key="c3",volume_id="v1",volume_title="卷A"},
            {kind="chapter",chapter_key="c4",volume_id="v1",volume_title="卷A"},
            {kind="chapter",chapter_key="c5",volume_id="v2",volume_title="卷B"},
            {kind="chapter",chapter_key="c6",volume_id="v2",volume_title="卷B"},
        })
        local sm = Packaging.matchDownloadedVolumes(shift_pubs, shift_vols)
        t.eq(#sm, 1, "boundary shift binds only the majority volume A', never B'")
        t.eq(sm[1].volume_title, "卷A"); t.eq(sm[1].volume_key, "vol:A")

        -- 50/50 split: tie in reverse direction -> neither rebinds automatically!
        local split_pubs = {{kind = "offline_volume", volume_key = "vol:S", archived = false,
            entries = {{chapter_key="s1"},{chapter_key="s2"},{chapter_key="s3"},{chapter_key="s4"}}}}
        local split_vols = Packaging.volumes({
            {kind="chapter",chapter_key="s1",volume_id="va",volume_title="上"},
            {kind="chapter",chapter_key="s2",volume_id="va",volume_title="上"},
            {kind="chapter",chapter_key="s3",volume_id="vb",volume_title="下"},
            {kind="chapter",chapter_key="s4",volume_id="vb",volume_title="下"},
        })
        t.eq(#Packaging.matchDownloadedVolumes(split_pubs, split_vols), 0, "equal split refuses automatic rebind")

        -- Merge of two equal downloaded volumes into one catalog volume: forward tie -> refuses rebind!
        local merge_pubs = {
            {kind="offline_volume",volume_key="vol:M1",archived=false,entries={{chapter_key="m1"},{chapter_key="m2"}}},
            {kind="offline_volume",volume_key="vol:M2",archived=false,entries={{chapter_key="m3"},{chapter_key="m4"}}},
        }
        local merge_vols = Packaging.volumes({
            {kind="chapter",chapter_key="m1",volume_id="vm",volume_title="合卷"},
            {kind="chapter",chapter_key="m2",volume_id="vm",volume_title="合卷"},
            {kind="chapter",chapter_key="m3",volume_id="vm",volume_title="合卷"},
            {kind="chapter",chapter_key="m4",volume_id="vm",volume_title="合卷"},
        })
        t.eq(#Packaging.matchDownloadedVolumes(merge_pubs, merge_vols), 0, "equal merge refuses automatic rebind")
    end)

    t.test("Packaging.slice splits by chapter count, XHTML bytes, and deduplicated asset bytes", function()
        -- Split by chapter count
        local items = {}
        for i = 1, 5 do items[i] = {entry = {chapter_key = "c" .. i}, xhtml_bytes = 100, assets = {}} end
        local by_ch = Packaging.slice(items, {max_chapters = 2, max_xhtml_bytes = 10000, max_asset_bytes = 10000})
        t.eq(#by_ch, 3); t.eq(#by_ch[1], 2); t.eq(#by_ch[2], 2); t.eq(#by_ch[3], 1)

        -- Split by XHTML bytes, including single oversized chapter
        local x_items = {
            {entry = {chapter_key = "a"}, xhtml_bytes = 600, assets = {}},
            {entry = {chapter_key = "b"}, xhtml_bytes = 600, assets = {}},
            {entry = {chapter_key = "huge"}, xhtml_bytes = 5000, assets = {}},
            {entry = {chapter_key = "c"}, xhtml_bytes = 200, assets = {}},
        }
        local by_x = Packaging.slice(x_items, {max_chapters = 10, max_xhtml_bytes = 1000, max_asset_bytes = 10000})
        t.eq(#by_x, 4)
        t.eq(by_x[3][1].entry.chapter_key, "huge")

        -- Deduplicated asset bytes within slice
        local a_items = {
            {entry = {chapter_key = "1"}, xhtml_bytes = 10, assets = {{name = "shared.png", bytes = 700}}},
            {entry = {chapter_key = "2"}, xhtml_bytes = 10, assets = {{name = "shared.png", bytes = 700}}},
            {entry = {chapter_key = "3"}, xhtml_bytes = 10, assets = {{name = "other.png", bytes = 500}}},
        }
        local by_a = Packaging.slice(a_items, {max_chapters = 10, max_xhtml_bytes = 10000, max_asset_bytes = 1000})
        t.eq(#by_a, 2, "shared asset counted once inside slice 1")
        t.eq(#by_a[1], 2); t.eq(#by_a[2], 1)
    end)

    t.test("Packaging.choosePublication enforces saved-revision -> pinned volume -> online priority and skips archived", function()
        local archived = {rend_id = "r0", revision = "rev0", epub_path = "/a/0.epub", kind = "offline_volume",
            pinned = true, archived = true, entries = {{chapter_key = "c2"}}}
        local online = {rend_id = "r1", revision = "rev1", epub_path = "/a/1.epub", kind = "online_chapter",
            pinned = false, archived = false, entries = {{chapter_key = "c2"}}}
        local vol = {rend_id = "r2", revision = "rev2", epub_path = "/a/2.epub", kind = "offline_volume",
            pinned = true, is_active = true, archived = false,
            entries = {{chapter_key = "c1"}, {chapter_key = "c2"}, {chapter_key = "c3"}}}
        local missing = {rend_id = "r3", revision = "rev3", epub_path = "/a/missing.epub", kind = "offline_volume",
            pinned = true, is_active = true, archived = false, entries = {{chapter_key = "c2"}}}
        local exists_calls = 0
        local exists = function(p) exists_calls = exists_calls + 1; return p ~= "/a/missing.epub" end
        local unrelated = {rend_id = "r9", revision = "rev9", epub_path = "/a/unrelated.epub", kind = "offline_volume",
            pinned = true, is_active = true, archived = false, entries = {{chapter_key = "c99"}}}

        local p, idx = Packaging.choosePublication({unrelated, archived, missing, online, vol}, "c2", {exists = exists})
        t.eq(p.rend_id, "r2"); t.eq(idx, 2)
        t.eq(exists_calls, 3, "exists() is skipped for archived and non-containing publications")

        -- Preferred saved revision beats pinned volume when both contain chapter_key
        local pref, pidx = Packaging.choosePublication({archived, online, vol}, "c2",
            {exists = exists, preferred_revision = "rev1"})
        t.eq(pref.rend_id, "r1"); t.eq(pidx, 1)

        -- Archived preferred revision is never returned
        local skip, sidx = Packaging.choosePublication({archived, online}, "c2",
            {exists = exists, preferred_revision = "rev0"})
        t.eq(skip.rend_id, "r1"); t.eq(sidx, 1)

        -- Online fallback when no pinned volume contains the chapter
        local on, oidx = Packaging.choosePublication({online}, "c2", {exists = exists})
        t.eq(on.rend_id, "r1"); t.eq(oidx, 1)
    end)
end
