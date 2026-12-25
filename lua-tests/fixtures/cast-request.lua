-- The two halves of a cast request that every double needs: the GUID of Ext.Utils.GenerateGuid, a
-- new one each time, and RuntimeFixture.SendCastRequest for a double without the real fixture.
local Cast, count = {}, 0
function Cast.Guid()
    count = count + 1
    return string.format('ca57ca57-0000-4000-8000-%012x', count)
end
function Cast.Send(request, options)
    if options == nil or options.Identified ~= false then request.RequestGuid = Cast.Guid() end
    local queue = Ext.System.ServerCastRequest[options ~= nil and options.Queue or 'NetworkStartRequests']
    queue[#queue + 1] = request
end
return Cast
