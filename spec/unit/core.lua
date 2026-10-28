return function(t)
    local Codec=require("esjzone.infra.codec")
    local Util=require("esjzone.domain.util")
    t.test("JSON roundtrip unicode and escapes",function()
        local input={name="你好🌙",nested={true,false,3.25},text="\n\t\"\\"}
        local output=Codec.decode(Codec.encode(input))
        t.eq(output.name,input.name); t.eq(output.nested[2],false); t.eq(output.text,input.text)
        t.eq(Codec.decode('"\\uD83C\\uDF19"'),"🌙")
    end)
    t.test("JSON rejects executable and ambiguous inputs",function()
        for _,raw in ipairs({'{"x":1,"x":2}', '01', '[1,]', '"\\uD800"','NaN','1e','1.','1.e2','{"x":function(){}}'}) do
            local ok=pcall(Codec.decode,raw); t.eq(ok,false)
        end
        local cyclic={}; cyclic.self=cyclic; t.eq(pcall(Codec.encode,cyclic),false)
    end)
    t.test("storage keys reject traversal and platform paths",function()
        for _,key in ipairs({'../x','/etc/passwd','C:/secret','a//b','a/','a\\b','a.b',''}) do t.ok(not Util.safeKey(key)) end
        t.ok(Util.safeKey('accounts/abc/progress/book-1'))
    end)
    t.test("Store backup recovery and account isolation",function()
        local Store=require("esjzone.infra.store")
        local root=os.getenv("ESJ_TEST_TMP") or ".work/unit-store"
        local store=Store.new{root=root}
        t.ok(store:put("accounts/a/progress",{seq=1}))
        t.ok(store:put("accounts/a/progress",{seq=2}))
        local f=assert(io.open(assert(store:path("accounts/a/progress")),"wb")); f:write('{"broken":'); f:close()
        t.eq(store:get("accounts/a/progress").seq,1)
        t.ok(store:put("accounts/a/progress",{seq=3}))
        t.eq(store:get("accounts/a/progress").seq,3)
        t.eq(store:get("accounts/b/progress","missing"),"missing")
        t.ok(store:remove("accounts/a/progress"))
        t.eq(store:get("accounts/a/progress","missing"),"missing")
    end)
    t.test("Store refuses newer schema and preserves last good state on rename failure",function()
        local Store=require("esjzone.infra.store")
        local store=Store.new{root=os.getenv("ESJ_TEST_TMP") or ".work/unit-store"}
        t.ok(store:put("fault/progress",{seq=1}))
        local rename=os.rename
        os.rename=function(from,to) -- luacheck: ignore 122 (bounded filesystem fault injection)
            if from:sub(-4)==".tmp" then return nil,"injected rename failure" end
            return rename(from,to)
        end
        local ok=store:put("fault/progress",{seq=2}); os.rename=rename -- luacheck: ignore 122
        t.ok(not ok); t.eq(store:get("fault/progress").seq,1)
        local path=assert(store:path("fault/progress"))
        local f=assert(io.open(path,"wb")); f:write('{"schema_version":2,"value":{"seq":99}}'); f:close()
        local value,e=store:get("fault/progress"); t.eq(value,nil); t.eq(e.code,"SCHEMA_UNSUPPORTED")
        local saved,se=store:put("fault/progress",{seq=3}); t.eq(saved,nil); t.eq(se.code,"SCHEMA_UNSUPPORTED")
        t.ok(store:remove("fault/progress"))
    end)
end
