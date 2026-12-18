--[[
    Commandes staff tapées comme en jeu (arguments bruts analysés selon les règles d'ox_lib)
    - /ploadtest 20 : un nombre est accepté (3.1.4 : paramètre typé 'string', ox_lib refusait
      « 20 » en silence et la commande ne faisait rien) ; /ploadtest clear supprime les véhicules
    luacheck: ignore 211 212 213 311 411 412 421 431 432
]]
local ctx = ...
local R = require 'tools.sim.runtime'
local config = require 'config.server'
local check = ctx.check
local Store = ctx.Store
local F = Store.F

local function countTest()
    local n = 0
    for _, rec in pairs(Store.records) do if (rec.flags & F.TEST) ~= 0 then n = n + 1 end end
    return n
end

local cmd = config.Commands.loadtest
local src = next(R.players)
local before = countTest()
local accepted = R.typeCommand(cmd, src, '20')
R.advance(500)
check('/ploadtest 20 : argument numérique accepté', accepted)
check('/ploadtest 20 : 20 véhicules de test créés', countTest() == before + 20, countTest() - before)
R.typeCommand(cmd, src, 'abc')
check('/ploadtest abc : sans effet', countTest() == before + 20)
R.typeCommand(cmd, src, '0')
check('/ploadtest 0 : sans effet', countTest() == before + 20)
R.typeCommand(cmd, src, 'clear')
R.advance(500)
check('/ploadtest clear : véhicules de test supprimés', countTest() == 0, countTest())
