local FILE = 'mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/Client/ClassSelection.lua'
local api = dofile(FILE)
local WIZARD = 'a865965f-501b-46e9-9eaa-7748e8c04d09'
local BARBARIAN = 'd8cadb42-0ff9-4049-afaf-e5d78d06a399'
local names = { [WIZARD] = 'Wizard', [BARBARIAN] = 'Barbarian' }
Ext = { StaticData = { Get = function(uuid, kind)
    assert(kind == 'ClassDescription', 'class identity comes from ClassDescription')
    return names[uuid] and { Name = names[uuid] }
end } }
-- Native VMSelectableClass reads back an empty Guid; only IDString identifies the class.
local function class(name)
    local value = setmetatable({}, { __tostring = function() return name end })
    return { Guid = '', GetProperty = function(_, key) if key == 'IDString' then return value end end }
end
local wizard, barbarian = class('Wizard'), class('Barbarian')
local model = { SelectableClasses = { barbarian, wizard }, SelectedClass = barbarian }
local state = {}
assert(api.Select(model, {}, state), 'existing plans must remain unchanged')
assert(model.SelectedClass == barbarian, 'a plan without a class never writes the native selection')
assert(not api.Select(model, { classUuid = WIZARD }, state), 'write needs a later observation')
assert(model.SelectedClass == wizard, 'must select the requested native list item by IDString')
assert(not api.Select(model, { classUuid = WIZARD }, state), 'one readback does not settle native selection')
assert(api.Select(model, { classUuid = WIZARD }, state), 'stable selection should continue')
assert(state.ClassSelection.Verified and state.ClassSelection.ClassName == 'Wizard', 'selection evidence missing')
local ok, reason = api.Select({ SelectableClasses = { barbarian } }, { classUuid = WIZARD }, {})
assert(not ok and reason == 'class-not-found', 'unknown class must not fall back')
ok, reason = api.Select({ SelectableClasses = { wizard, class('Wizard') } }, { classUuid = WIZARD }, {})
assert(not ok and reason == 'class-ambiguous', 'duplicate IDString must be rejected')
ok, reason = api.Select({ SelectableClasses = { wizard } }, { classUuid = '00000000-0000-0000-0000-000000000000' }, {})
assert(not ok and reason == 'class-definition-unavailable', 'an unknown ClassDescription must fail closed')
ok, reason = api.Select({ SelectableClasses = { { Guid = WIZARD } } }, { classUuid = WIZARD }, {})
assert(not ok and reason == 'class-not-found', 'a Guid field alone is not accepted as class identity')
model.SelectedClass = barbarian
assert(not api.Select(model, { classUuid = WIZARD }, state), 'native rollback must not be accepted')
assert(model.SelectedClass == barbarian, 'never retry a class write after rollback')
Ext = nil
print('BG3 class selection: 12 assertions passed')
