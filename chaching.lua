addon.name = 'chaching'
addon.author = 'Nyhirah'
addon.version = '1.1.1'
addon.desc = 'Records your bazaar sales and shows them in game.'

require('common')
local imgui = require('imgui')
local settings = require('settings')

local defaults = T{
    x = 100, y = 100, width = 650, height = 440,
    family = 'Tahoma', size = 15, thickness = 1,
    textColor = { 1, 0.94, 0.79, 1 }, outlineColor = { 0, 0, 0, 1 },
}
local config = settings.load(defaults)
settings.register('settings', 'chaching_settings', function(updated)
    config = updated
end)
local open = { false }
local editing, positionPending = false, true
local character, historyPath, writeError
local sales, visitors = {}, {}
local offset = 0
local settingsChangedAt
local view, sortBy = 'Sales', 'Units'
local listings, listingStarts, listingPath, listingError = {}, {}, nil, nil
local nextScan = 0

local function money(value)
    return (tostring(value):reverse():gsub('(%d%d%d)', '%1,'):reverse():gsub('^,', '')) .. ' gil'
end

local function itemKey(name)
    name = name:lower():gsub('^the ', ''):gsub('^an? ', '')
    return name:gsub('%s+', ' '):gsub('^%s+', ''):gsub('%s+$', '')
end

local function addSale(sale)
    sales[#sales + 1] = sale
end

local function selectCharacter()
    local name = AshitaCore:GetMemoryManager():GetParty():GetMemberName(0)
    if not name or not name:match('^[%w]+$') then return false end
    if character == name then return true end

    character = name
    sales, visitors = {}, {}
    offset, writeError = 0, nil
    local directory = AshitaCore:GetInstallPath() .. '/config/addons/chaching/'
    ashita.fs.create_dir(directory)
    listings, listingStarts, listingError, nextScan = {}, {}, nil, 0
    listingPath = directory .. name .. '-listings.tsv'
    local listingFile = io.open(listingPath, 'r')
    if listingFile then
        for line in listingFile:lines() do
            local slot, id, first = line:match('^(%d+)\t(%d+)\t(%d+)$')
            if slot then
                slot, id, first = tonumber(slot), tonumber(id), tonumber(first)
                listingStarts[slot] = id > 0 and { id = id, first = first } or nil
            end
        end
        listingFile:close()
    end
    historyPath = directory .. name .. '-sales.tsv'
    local file = io.open(historyPath, 'r')
    if file then
        for line in file:lines() do
            local time, buyer, quantity, gil, item = line:match('^(%d+)\t(%w+)\t(%d+)\t([%d%-]+)\t([^\t]+)$')
            if time then
                addSale({ time = tonumber(time), buyer = buyer, quantity = tonumber(quantity),
                    gil = tonumber(gil), item = item })
            end
        end
        file:close()
    end
    return true
end

local function saveSale(sale)
    addSale(sale)
    local file = io.open(historyPath, 'a')
    if not file then
        writeError = 'Sales history could not be written to disk.'
        return
    end
    local ok = file:write(('%d\t%s\t%d\t%s\t%s\n'):format(sale.time, sale.buyer,
        sale.quantity, sale.gil or '-', sale.item:gsub('[\t\r\n]', ' ')))
    local closed = file:close()
    if not ok or not closed then writeError = 'Sales history could not be written to disk.' end
end

-- Keep observed ages per inventory slot. Repricing leaves the age intact.
local function scanListings(now)
    local inv = AshitaCore:GetMemoryManager():GetInventory()
    local maxSlots = math.min(inv:GetContainerCountMax(0), 80)
    if maxSlots < 1 then return end
    local resources = AshitaCore:GetResourceManager()
    local current, changes = {}, {}
    for slot = 1, maxSlots do
        local item = inv:GetContainerItem(0, slot)
        local previous = listingStarts[slot]
        if item and item.Id > 0 and item.Count > 0 and (item.Price > 0 or item.Flags == 0x19) then
            local id = tonumber(item.Id)
            local first = previous and previous.id == id and previous.first or now
            local resource = resources:GetItemById(id)
            current[slot] = {
                id = id, first = first, quantity = tonumber(item.Count), price = tonumber(item.Price),
                name = resource and resource.Name and resource.Name[1] or ('Item %d'):format(id),
            }
            if not previous or previous.id ~= id then
                changes[#changes + 1] = ('%d\t%d\t%d\n'):format(slot, id, first)
            end
        elseif previous then
            changes[#changes + 1] = ('%d\t0\t0\n'):format(slot)
        end
    end
    listings = current
    if #changes == 0 then return end
    local file = io.open(listingPath, 'a')
    local written, closed
    if file then
        written = file:write(table.concat(changes))
        closed = file:close()
    end
    if written and closed then
        listingStarts, listingError = current, nil
    else
        listingError = 'Listing ages could not be saved.'
    end
end

local function collectPrices()
    local prices = {}
    local inv = AshitaCore:GetMemoryManager():GetInventory()
    local resources = AshitaCore:GetResourceManager()
    for slot = 1, math.min(inv:GetContainerCountMax(0), 80) do
        local item = inv:GetContainerItem(0, slot)
        if item and item.Id > 0 and item.Count > 0 and (item.Price > 0 or item.Flags == 0x19) then
            local resource = resources:GetItemById(item.Id)
            if resource then
                local function record(names)
                    for language = 1, 2 do
                        local name = names and names[language]
                        if name and name ~= '' then
                            local key = itemKey(name)
                            local previous = prices[key]
                            if item.Price == 0 or (previous ~= nil and previous ~= item.Price) then
                                prices[key] = false
                            else
                                prices[key] = item.Price
                            end
                        end
                    end
                end
                record(resource.Name)
                record(resource.LogNameSingular)
                record(resource.LogNamePlural)
            end
        end
    end
    return prices
end

ashita.events.register('text_in', 'chaching_sales', function(e)
    if e.injected then return end
    local raw = e.message or e.message_modified
    if not raw or not (raw:find('your bazaar', 1, true) or raw:find(' bought ', 1, true)) then return end
    if not selectCharacter() then return end
    local message = raw:strip_colors():strip_translate(true)
    message = message:gsub('^%s+', ''):gsub('%s+$', '')

    local visitor = message:match('^(%a+) begins to browse the merchandise in your bazaar%.$')
    if visitor then
        visitors[visitor] = collectPrices()
        return
    end
    visitor = message:match('^(%a+) leaves your bazaar%.$')
    if visitor then
        visitors[visitor] = nil
        return
    end

    local buyer, description = message:match('^(%a+) bought ([^\r\n]+)%.$')
    local prices = buyer and visitors[buyer]
    if not prices then return end
    local quantity, item = description:match('^(%d+) (.+)$')
    if quantity then
        quantity = tonumber(quantity)
        if quantity < 1 then return end
    else
        quantity, item = 1, description:gsub('^an? ', ''):gsub('^the ', '')
    end
    local unitPrice = prices[itemKey(item)]
    saveSale({ time = os.time(), buyer = buyer, quantity = quantity, item = item,
        gil = unitPrice and unitPrice * quantity or nil })
end)

-- A zone change closes any bazaar that was being viewed.
ashita.events.register('packet_in', 'chaching_zone', function(e)
    if e.id == 0x00A then
        visitors, listings = {}, {}
        nextScan = os.time() + 10
    end
end)

local fontChoices = {
    { name = 'Game default' },
    { name = 'Tahoma', file = 'tahoma.ttf' },
    { name = 'Segoe UI', file = 'segoeui.ttf' },
    { name = 'Arial', file = 'arial.ttf' },
    { name = 'Consolas', file = 'consola.ttf' },
}
local loadedFonts = {}

ashita.events.register('load', 'chaching_load_fonts', function()
    local directory = (os.getenv('WINDIR') or 'C:\\Windows') .. '\\Fonts\\'
    for _, choice in ipairs(fontChoices) do
        if choice.file then
            local path = directory .. choice.file
            local file = io.open(path, 'rb')
            if file then
                file:close()
                local ok, result = pcall(imgui.AddFontFromFileTTF, path, 17)
                if ok and result then loadedFonts[choice.name] = result end
            end
        end
    end
end)

local function showText(text)
    local font = loadedFonts[config.family]
    local pushed = font and pcall(imgui.PushFont, font)
    imgui.SetWindowFontScale(config.size / imgui.GetFontSize())
    local edge = config.thickness
    local width = math.max(1, imgui.GetContentRegionAvail() - edge * 2)
    local draw = imgui.GetWindowDrawList()
    local fill = imgui.GetColorU32(config.textColor)
    local outline = imgui.GetColorU32(config.outlineColor)
    local x, y = imgui.GetCursorScreenPos()
    local lineHeight = imgui.GetTextLineHeight()
    local row = 0

    local function drawLine(line)
        local left, top = x + edge, y + edge + row * lineHeight
        if line ~= '' then
            if edge > 0 then
                for dy = -edge, edge, edge do
                    for dx = -edge, edge, edge do
                        if dx ~= 0 or dy ~= 0 then
                            draw:AddText({ left + dx, top + dy }, outline, line)
                        end
                    end
                end
            end
            draw:AddText({ left, top }, fill, line)
        end
        row = row + 1
    end

    for paragraph in (text .. '\n'):gmatch('([^\n]*)\n') do
        local line = ''
        for word in paragraph:gmatch('%S+') do
            local candidate = line == '' and word or (line .. ' ' .. word)
            if line ~= '' and imgui.CalcTextSize(candidate) > width then
                drawLine(line)
                line = word
            else
                line = candidate
            end
        end
        drawLine(line)
    end

    imgui.Dummy({ 1, row * lineHeight + edge * 2 })
    imgui.SetWindowFontScale(1)
    if pushed then imgui.PopFont() end
end

local function controls()
    local size, thickness = { config.size }, { config.thickness }
    local changed = false
    imgui.PushItemWidth(-1)
    imgui.Text('Font family')
    local selected = loadedFonts[config.family] and config.family or 'Game default'
    if imgui.BeginCombo('##font_family', selected) then
        for _, choice in ipairs(fontChoices) do
            if (not choice.file or loadedFonts[choice.name]) and imgui.Selectable(choice.name, choice.name == selected) then
                config.family, changed = choice.name, true
            end
        end
        imgui.EndCombo()
    end
    imgui.Text('Font size')
    if imgui.SliderInt('##font_size', size, 10, 26) then
        config.size, changed = size[1], true
    end
    imgui.Text('Text color')
    if imgui.ColorEdit4('##text_color', config.textColor) then changed = true end
    imgui.Text('Outline color')
    if imgui.ColorEdit4('##outline_color', config.outlineColor) then changed = true end
    imgui.Text('Outline thickness')
    if imgui.SliderInt('##outline_thickness', thickness, 0, 2) then
        config.thickness, changed = thickness[1], true
    end
    imgui.PopItemWidth()
    if imgui.Button('Reset to defaults') then
        config.family, config.size, config.thickness = defaults.family, defaults.size, defaults.thickness
        config.textColor, config.outlineColor = { unpack(defaults.textColor) }, { unpack(defaults.outlineColor) }
        changed = true
    end
    if changed then settingsChangedAt = os.time() end
end

local function tableView(id, headers, rows)
    local flags = bit.bor(ImGuiTableFlags_RowBg, ImGuiTableFlags_BordersInnerH,
        ImGuiTableFlags_SizingStretchProp)
    if not imgui.BeginTable(id, #headers, flags) then return end
    for index, header in ipairs(headers) do
        imgui.TableSetupColumn(header, ImGuiTableColumnFlags_WidthStretch, index == 1 and 2.2 or 1, 0)
    end
    imgui.TableHeadersRow()
    for _, row in ipairs(rows) do
        imgui.TableNextRow()
        for column, value in ipairs(row) do
            imgui.TableSetColumnIndex(column - 1)
            showText(tostring(value))
        end
    end
    imgui.EndTable()
end

local todaySales, todayTotal, todayUnknown = {}, 0, 0
local reportDate, reportSales, reportCount

local function report(now)
    local date = os.date('%Y-%m-%d', now)
    if date ~= reportDate or sales ~= reportSales then offset = 0 end
    if date ~= reportDate or sales ~= reportSales or #sales ~= reportCount then
        reportDate, reportSales, reportCount = date, sales, #sales
        todaySales, todayTotal, todayUnknown = {}, 0, 0
        for _, sale in ipairs(sales) do
            if os.date('%Y-%m-%d', sale.time) == date then
                todaySales[#todaySales + 1] = sale
                todayTotal = todayTotal + (sale.gil or 0)
                todayUnknown = todayUnknown + (sale.gil and 0 or 1)
            end
        end
    end

    local summary = ('Today: %d sales  |  Known proceeds %s'):format(#todaySales, money(todayTotal))
    if todayUnknown > 0 then summary = summary .. ('  |  %d unknown'):format(todayUnknown) end
    imgui.TextWrapped(summary)
    if writeError then imgui.TextWrapped(writeError) end
    if #todaySales == 0 then
        showText('No sales recorded today.')
        return
    end
    local pageSize = 12
    if imgui.Button('Newer') then offset = math.max(0, offset - pageSize) end
    imgui.SameLine()
    if imgui.Button('Older') and offset + pageSize < #todaySales then offset = offset + pageSize end
    imgui.SameLine()
    local count = math.min(pageSize, #todaySales - offset)
    imgui.Text(('%d-%d of %d'):format(offset + 1, offset + count, #todaySales))
    local rows = {}
    for i = 1, count do
        local sale = todaySales[#todaySales - offset - i + 1]
        rows[i] = { sale.item, sale.quantity, sale.buyer,
            os.date('%b %d %H:%M', sale.time), sale.gil and money(sale.gil) or 'Unknown' }
    end
    tableView('recent_sales', { 'Item', 'Qty', 'Buyer', 'Sold', 'Gil' }, rows)
end

-- Resolve singular and plural chat names through the same item aliases used for prices.
local summaryAliases
local function summaryName(item)
    if not summaryAliases then
        summaryAliases = {}
        local resources = AshitaCore:GetResourceManager()
        for id = 1, 65535 do
            local resource = resources:GetItemById(id)
            local name = resource and resource.Name and resource.Name[1]
            if name and name ~= '' then
                local function add(alias)
                    if not alias or alias == '' then return end
                    local key = itemKey(alias)
                    local old = summaryAliases[key]
                    summaryAliases[key] = (old == nil or old == name) and name or false
                end
                add(name)
                add(resource.LogNameSingular and resource.LogNameSingular[1])
                add(resource.LogNamePlural and resource.LogNamePlural[1])
            end
        end
    end
    return summaryAliases[itemKey(item)] or item
end

local summary, summaryAt, summarySales, summarySaleCount
local function summaryReport(now)
    if summaryAt ~= now or summarySales ~= sales or summarySaleCount ~= #sales then
        summary, summaryAt, summarySales, summarySaleCount = {}, now, sales, #sales
        local byItem = {}
        for _, sale in ipairs(sales) do
            if sale.time >= now - 30 * 86400 and sale.time <= now then
                local name = summaryName(sale.item)
                local key = itemKey(name)
                local row = byItem[key]
                if not row then
                    row = { name = name, Units = 0, Purchases = 0, Days = 0, Gil = 0, missing = 0, dates = {} }
                    byItem[key] = row
                    summary[#summary + 1] = row
                end
                row.Units = row.Units + sale.quantity
                row.Purchases = row.Purchases + 1
                row.Gil = row.Gil + (sale.gil or 0)
                row.missing = row.missing + (sale.gil and 0 or 1)
                local date = os.date('%Y-%m-%d', sale.time)
                if not row.dates[date] then
                    row.dates[date], row.Days = true, row.Days + 1
                end
            end
        end
    end
    imgui.TextWrapped('Sales in the last 30 days. * Gil total is partial.')
    if #summary == 0 then
        showText('No sales recorded in this period.')
        return
    end
    if imgui.BeginCombo('Sort by', sortBy) then
        for _, field in ipairs({ 'Units', 'Purchases', 'Days', 'Gil', 'Item' }) do
            if imgui.Selectable(field, sortBy == field) then sortBy = field end
        end
        imgui.EndCombo()
    end
    table.sort(summary, function(a, b)
        if sortBy ~= 'Item' and a[sortBy] ~= b[sortBy] then return a[sortBy] > b[sortBy] end
        return a.name:lower() < b.name:lower()
    end)
    local rows = {}
    for i, row in ipairs(summary) do
        local gil = row.missing == row.Purchases and 'Unknown'
            or money(row.Gil) .. (row.missing > 0 and '*' or '')
        rows[i] = { row.name, row.Units, row.Purchases, row.Days, gil }
    end
    tableView('monthly_sales', { 'Item', 'Units', 'Purchases', 'Days', 'Known gil' }, rows)
end

local function listingReport(now)
    imgui.TextWrapped('Oldest first. Age is measured from first observation and can be affected by changes while tracking is off.')
    if listingError then imgui.TextWrapped(listingError) end
    local entries, rows = {}, {}
    for slot, listing in pairs(listings) do
        entries[#entries + 1] = { slot = slot, listing = listing }
    end
    table.sort(entries, function(a, b)
        if a.listing.first == b.listing.first then return a.slot < b.slot end
        return a.listing.first < b.listing.first
    end)
    for i, entry in ipairs(entries) do
        local listing = entry.listing
        local minutes = math.floor(math.max(0, now - listing.first) / 60)
        local age = minutes >= 1440 and ('%dd %dh'):format(math.floor(minutes / 1440), math.floor(minutes / 60) % 24)
            or ('%dh %dm'):format(math.floor(minutes / 60), minutes % 60)
        rows[i] = { listing.name, listing.quantity, listing.price > 0 and money(listing.price) or 'Unknown', age }
    end
    if #rows == 0 then
        showText('No active listings detected.')
        return
    end
    tableView('open_listings', { 'Item', 'Qty', 'Each', 'Observed age' }, rows)
end

ashita.events.register('command', 'chaching_command', function(e)
    if e.command:lower():match('^%s*/chaching%s*$') then
        e.blocked = true
        open[1] = not open[1]
    end
end)

ashita.events.register('d3d_present', 'chaching_window', function()
    if settingsChangedAt and os.time() - settingsChangedAt >= 2 then
        settings.save()
        settingsChangedAt = nil
    end
    local now = os.time()
    if now >= nextScan then
        nextScan = now + 5
        local memory = AshitaCore:GetMemoryManager()
        if memory:GetPlayer():GetLoginStatus() == 2 and memory:GetParty():GetMemberIsActive(0) > 0
            and selectCharacter() then
            scanListings(now)
        end
    end
    if not open[1] then return end
    local loggedIn = selectCharacter()
    if positionPending then
        imgui.SetNextWindowPos({ config.x, config.y }, ImGuiCond_Always)
        imgui.SetNextWindowSize({ config.width, config.height }, ImGuiCond_Always)
        positionPending = false
    end
    imgui.SetNextWindowSizeConstraints({ 390, 280 }, { 2000, 1600 })
    local draw = imgui.Begin('ChaChing', open, ImGuiWindowFlags_NoSavedSettings)
    if draw then
        local x, y = imgui.GetWindowPos()
        local width, height = imgui.GetWindowSize()
        if x ~= config.x or y ~= config.y or width ~= config.width or height ~= config.height then
            config.x, config.y, config.width, config.height = x, y, width, height
            settingsChangedAt = os.time()
        end
        if imgui.Button(editing and 'Sales' or 'Settings') then editing = not editing end
        imgui.Separator()
        if editing then
            showText('Preview  |  2 x jade cells  |  10,000 gil')
            imgui.Separator()
            controls()
        elseif loggedIn then
            for index, name in ipairs({ 'Sales', 'Last 30 Days', 'Still Listed' }) do
                if index > 1 then imgui.SameLine() end
                local active = view == name
                if active then imgui.PushStyleColor(ImGuiCol_Button, { 0.38, 0.27, 0.13, 1 }) end
                if imgui.Button(name) then view = name end
                if active then imgui.PopStyleColor() end
            end
            imgui.Separator()
            if view == 'Last 30 Days' then
                summaryReport(now)
            elseif view == 'Still Listed' then
                listingReport(now)
            else
                report(now)
            end
        else
            showText('Log in to view your bazaar sales.')
        end
    end
    imgui.End()
end)

ashita.events.register('unload', 'chaching_save', function()
    settings.save()
end)

