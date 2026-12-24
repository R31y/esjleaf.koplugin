-- Live evidence gate. Change only after a reviewed real-site experiment.
return {
    history_read = "yes", -- inherited 2026-10-27 research
    history_write = "visit_chapter", -- verified 2026-10-27: a signed-in chapter visit sets 最後觀看
    remote_precision = "chapter", -- only chapter links have been observed
    chapter_fetch_side_effect = "accepted", -- user accepted 2026-10-27: may update 最後觀看
    anonymous_fetch = "no", -- 2026-10-27: anonymous novel pages redirect to the forum
    favorite_write = "unknown",
    password_chapter = "yes",
    history_pagination = "unknown",
    session_context_bound = true,
}
