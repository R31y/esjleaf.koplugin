# Frozen interfaces v1 (2026-10-27)

Runtime Lua 5.1/LuaJIT; all modules `esjzone.*`. Functions use `value, error` returns; errors are tables `{code,message,retryable}`. This is an implementation convention for the plan's Result; no thrown errors across services. Constructor convention `Module.new(options)` (dot), methods `object:method(...)` (colon).

## Ownership

- Lead: main.lua, _meta.lua, domain/*, infra/store.lua, infra/codec.lua, services/application.lua, ui/*, root docs, integration.
- Protocol agent: adapters/esj/*, infra/http.lua, infra/cookiejar.lua, services/sync.lua, spec/unit/protocol*, tools/live_probe.py, docs/protocol*, docs/adr/*, docs/esj-capabilities.json.
- Environment agent: scripts/*, tools/mock_esj.py, .github/*, spec/contract/*, spec/koreader/*, docs/environment*, versions.lock.
- Reading agent: infra/epub.lua, services/reading.lua, services/download.lua, koreader/reader_port.lua, koreader/worker.lua, spec/unit/reading*, docs/reader*.

No agent commits independently. Coordinate interface changes through Lead.

## Ports

- `Covers:cached(book)` retains full integrity verification. `cached(book,true)` is the UI-only lookup: no image-content reads, nil for an unverified/expired/changed pair. `peek(book)` is a memory-only scheduling hint, not an integrity check. A cover child calls `verification(book)` after successful verification/commit; the parent calls `accept(book,receipt)` with that private IPC receipt, reconstructing its own cache path. Receipts expire after 60 seconds and the index holds at most 256 entries.
- `Shell:refreshCovers(changed_ids)` updates visible cover slots only; no page rebuild, focus reset or decoding of unrelated images. `K.cover(options)` owns its image and exposes `setCoverPath(path)` with fixed dimensions. Closed views ignore late updates.

- `Store.new{root=..., codec=...}`; `store:get(key, default)`; `store:put(key,value)`; `store:remove(key)` -> true/error. Keys relative slash paths without extension; snapshots JSON and versioned. Inject KOReader JSON (`json.encode/decode`) or test codec. Content bytes are separate files. Atomic backup and recovery. Remembered login credentials are stored in plaintext at `credentials/current`, bound to their account and removed when remembering is disabled, on logout, or on session import.
- `Http.new{origin=..., jar=..., test_mode=false}`; `http:request{method='GET',path='/...',headers={},body=nil,anonymous=false}` -> `{status,body,headers}` or error. Cookie jar changes only in worker copies; parent commits state. Only canonical HTTPS origin in production; localhost HTTP requires explicit constructor test_mode, never persisted user setting.
- `Client.new{http=...,store=...}`; `client:login(email,password,remember)` -> account `{account_key,display_name,origin}`; `validateSession()`, `logout()`, `home()`, `favorites(cursor)`, `history(cursor)`, `search(query,opts,cursor)`, `list(opts,cursor)`, `detail(book_id)`, `chapter(entry,opts)`, `setFavorite(book_id,desired)`, `visitChapter(entry)`.
- Page `{items={},next_cursor?,page_number?}`. Home `{sections={{title,items={Book}}}}`. Book `{book_id,canonical_url,title,author?,summary?,tags?}`. Detail Book adds `entries={Chapter}`. Chapter `{chapter_key,source_url,title,book_id,kind='chapter',access_state?}`; IDs are strings; chapter_key canonical path `/forum/F/C.html`. Chapter response `{chapter_key,title,xhtml,content_revision,asset_refs={},completeness}`. `chapter(entry,{anonymous=true,password?})` refuses unsafe authenticated downloads absent verified capability.
- `Reading.new{store,client,root,epub,reader?}`; `reading:prepare(book,entries,opts)` -> Publication `{book_id,revision,epub_path,chapter_to_href={},entries={}}`, cached chapters reused; `reading:open(publication)` via reader. No reading intent on prepare/open.
- `Epub.build{path,title,book_id,revision,chapters={{chapter_key,title,xhtml,path?}},assets={}}` -> Publication or error. Output immutable/versioned; chapters may be file-backed to bound memory; ZIP writer KOReader or pure Lua streaming, no shell zip runtime dependency.
- `ReaderPort.new{store,on_intent=fn}`; `reader:open(publication)`; `reader:attach(ui,publication)`; `reader:observe(ui,event)`; `reader:save(ui)`; `reader:suspend()`. Native KOReader docsettings owns same-file exact XPointer; plugin snapshot includes chapter identity, revision, xpointer/local_seq. Suppress restoration/layout events.
- `Worker.run(label,fn)` -> value/error executes fn in Trapper subprocess, cancellable; no UI mutations in fn. Parent serial busy lock. Explicit worker results include updated client/session snapshots where needed.
- Sync state `Sync.new{store,client,account_key,generation}`; `observe(position)` persists local and latest per-book outbox before network; `syncBook(book_id)` reads remote and uploads actual local reading when different, then verifies by readback; unknown history_write must refuse. `queueLocal(book_id)` recreates outbox from saved progress without modifying the exact local position; `resolveLocal(book_id)` queues and syncs it for explicit overwrite, including previously confirmed records. Remote fingerprint is chapter key per book, absent bounded history is unknown not zero. `pending_confirmation` retains the event when the write was accepted but the history read does not yet match.
- `App:readCache(kind,args)` reads the current account's persistent page without worker/network work. `Screens:cachedView` paints it first, uses a 12-hour freshness interval, and prevents late background results from reopening closed views; search deliberately retains network-first behavior.
- Same-account pending sync survives a new session generation after a successful authenticated history read. Cross-account events and stale callbacks are rejected; a newer local intent prevents an older one from being uploaded or cleared. Sync uses the user's local-priority policy rather than picking the furthest chapter.
- `Download:prepareRemoval(selection)` builds remaining chapters offline in a worker, returning a plan; `commitRemoval(plan)` verifies account and index signatures before committing and removing original EPUBs. Progress, outbox, source caches and original native sidecars are retained.

## Safety gates

Unknown real capabilities stay unknown. No speculative progress endpoint. No authenticated prefetch/download absent live no-side-effect evidence. Cross-chapter live probe credentials via private terminal input only; public outputs aggregate structure and experiment PASS/BLOCKED, no account/private titles/headers.
