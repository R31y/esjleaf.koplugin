local Codec = require("esjzone.infra.codec")
local Errors = require("esjzone.domain.errors")
local Util = require("esjzone.domain.util")
local Store = {}; Store.__index = Store
local function filesystem()
    local ok, fs = pcall(require, "libs/libkoreader-lfs")
    if not ok then fs = require("lfs") end
    return fs
end
function Store.new(opts)
    assert(type(opts.root)=="string" and #opts.root>0, "Store root required")
    local sync=opts.sync
    if sync==nil then local ok,ffiutil=pcall(require,"ffi/util"); if ok then sync=ffiutil end end
    return setmetatable({root=opts.root:gsub("[/\\]+$", ""), codec=opts.codec or Codec,
        fs=opts.fs or filesystem(),sync=sync,max_bytes=opts.max_bytes or 4*1024*1024}, Store)
end
function Store:_syncDirectory(path)
    if not self.sync then return true end
    local ok,synced=pcall(self.sync.fsyncDirectory,path)
    if not ok or not synced then return nil,Errors.new("STORAGE_DURABILITY","无法同步数据目录到存储设备") end
    return true
end
function Store:mkdir(path)
    if self.fs.attributes(path,"mode")=="directory" then return true end
    local parent=path:match("^(.*)[/\\][^/\\]+$")
    if parent and parent~=path and parent~="" then local ok,e=self:mkdir(parent); if not ok then return nil,e end end
    local ok=self.fs.mkdir(path)
    if not ok and self.fs.attributes(path,"mode")~="directory" then return nil,Errors.new("DISK_FULL","无法创建数据目录") end
    return true
end
function Store:path(key)
    if not Util.safeKey(key) then return nil,Errors.new("INVALID_PATH","无效存储键") end
    return self.root.."/"..key..".json"
end
function Store:_read(path)
    local f=io.open(path,"rb"); if not f then return nil,"missing" end
    local raw=f:read(self.max_bytes+1); f:close()
    if not raw or #raw>self.max_bytes then return nil,"invalid" end
    local ok,envelope=pcall(self.codec.decode,raw)
    if ok and type(envelope)=="table" and envelope.schema_version and envelope.schema_version~=1 then return nil,"schema" end
    if not ok or type(envelope)~="table" or envelope.schema_version~=1 or envelope.value==nil then return nil,"invalid" end
    return envelope.value
end
function Store:get(key,default)
    local path,e=self:path(key); if not path then return nil,e end
    local value,reason=self:_read(path)
    if value~=nil then return value end
    if reason=="schema" then return nil,Errors.new("SCHEMA_UNSUPPORTED","数据版本不受此插件支持，已拒绝降级写入") end
    local backup,backup_reason=self:_read(path..".bak")
    if backup~=nil then return backup end
    if reason=="missing" and backup_reason=="missing" then return default end
    return nil,Errors.new("STORAGE_CORRUPT","数据快照损坏，已保留原文件")
end
function Store:put(key,value)
    local path,e=self:path(key); if not path then return nil,e end
    local ok,raw=pcall(self.codec.encode,{schema_version=1,value=value})
    if not ok or #raw>self.max_bytes then return nil,Errors.new("STORAGE_INVALID","数据格式或大小超限") end
    ok,e=self:mkdir(path:match("^(.*)/[^/]+$")); if not ok then return nil,e end
    local tmp=path..".tmp"; local f=io.open(tmp,"wb")
    if not f then return nil,Errors.new("DISK_FULL","无法写入临时快照") end
    local written=f:write(raw); local flushed=f:flush()
    local synced=true
    if written and flushed and self.sync then
        local called,result=pcall(self.sync.fsyncOpenedFile,f,true); synced=called and result
    end
    local closed=f:close()
    if not written or not flushed or not synced or not closed then os.remove(tmp); return nil,Errors.new("DISK_FULL","快照未完整写入存储设备") end
    -- The last valid snapshot is retained even across a crash between renames.
    local old,old_reason=self:_read(path)
    if old_reason=="schema" then os.remove(tmp); return nil,Errors.new("SCHEMA_UNSUPPORTED","数据版本不受支持，未改写快照") end
    if old~=nil then
        local bak=path..".bak"; local bf=io.open(bak,"rb")
        if bf then bf:close(); if not os.remove(bak) then os.remove(tmp); return nil,Errors.new("STORAGE_WRITE","无法轮换备份") end end
        if not os.rename(path,bak) then os.remove(tmp); return nil,Errors.new("STORAGE_WRITE","无法保存旧快照") end
    elseif self.fs.attributes(path) then
        -- A validated backup permits recovery. Preserve corrupt input as well.
        local backup=self:_read(path..".bak")
        if backup==nil then os.remove(tmp); return nil,Errors.new("STORAGE_CORRUPT","没有有效备份，未覆盖损坏的快照") end
        local quarantine=path..".corrupt"; local index=0
        while self.fs.attributes(quarantine) do index=index+1; quarantine=path..".corrupt-"..index end
        if not os.rename(path,quarantine) then os.remove(tmp); return nil,Errors.new("STORAGE_WRITE","无法保留损坏的快照") end
    end
    local directory=path:match("^(.*)/[^/]+$")
    local durable,durability_error=self:_syncDirectory(directory)
    if not durable then return nil,durability_error end
    if not os.rename(tmp,path) then return nil,Errors.new("STORAGE_WRITE","无法提交快照；备份仍可恢复") end
    return self:_syncDirectory(directory)
end
function Store:remove(key)
    local path,e=self:path(key); if not path then return nil,e end
    local suffixes={"",".bak",".tmp",".corrupt"}
    local index=1
    while self.fs.attributes(path..".corrupt-"..index) do suffixes[#suffixes+1]=".corrupt-"..index; index=index+1 end
    for _,suffix in ipairs(suffixes) do
        local target=path..suffix
        if self.fs.attributes(target) and not os.remove(target) then return nil,Errors.new("STORAGE_WRITE","无法移除会话快照") end
    end
    if self.fs.attributes(path:match("^(.*)/[^/]+$")) then return self:_syncDirectory(path:match("^(.*)/[^/]+$")) end
    return true
end
return Store
