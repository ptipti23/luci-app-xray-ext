local ROUTER_DEVICE_ID_PATH = "/etc/xray_ext/device_id"
local identity_cache = nil


local function trim(value)
    if value == nil then
        return ""
    end

    local value_type = type(value)

    if value_type ~= "string" and value_type ~= "number" then
        return ""
    end

    return (tostring(value):gsub("^%s+", ""):gsub("%s+$", ""))
end


local function shell_quote(value)
    value = tostring(value)

    return "'" ..
        value:gsub("'", "'\\''") ..
        "'"
end


local function read_identity_file(path)
    local file = io.open(path, "r")

    if not file then
        return nil
    end

    local value = file:read("*a") or ""
    file:close()

    return trim(value)
end


local function valid_device_id(value)
    return type(value) == "string"
        and #value == 16
        and value:match("^[0-9a-f]+$") ~= nil
end


local function get_device_id()
    local current = read_identity_file(ROUTER_DEVICE_ID_PATH)

    if valid_device_id(current) then
        return current
    end

    local mkdir_result = os.execute(
        "mkdir -p /etc/xray_ext >/dev/null 2>&1"
    )

    if mkdir_result ~= 0 and mkdir_result ~= true then
        return nil, "cannot create /etc/xray_ext"
    end

    local uuid_pipe = io.popen(
        "cat /proc/sys/kernel/random/uuid 2>/dev/null",
        "r"
    )

    if not uuid_pipe then
        return nil, "cannot generate router UUID"
    end

    local uuid = uuid_pipe:read("*a") or ""
    uuid_pipe:close()

    local device_id = uuid
        :gsub("[^0-9a-fA-F]", "")
        :sub(1, 16)
        :lower()

    if not valid_device_id(device_id) then
        return nil, "generated router UUID is invalid"
    end

    local temp_path =
        ROUTER_DEVICE_ID_PATH .. ".tmp." .. device_id

    local file, open_error = io.open(temp_path, "w")

    if not file then
        return nil, "cannot create router ID file: " ..
            tostring(open_error)
    end

    local write_ok, write_error =
        file:write(device_id, "\n")

    local close_ok, close_error = file:close()

    if not write_ok or not close_ok then
        os.remove(temp_path)

        return nil, "cannot write router ID: " ..
            tostring(write_error or close_error)
    end

    local chmod_result = os.execute(
        "chmod 600 " .. shell_quote(temp_path) ..
        " >/dev/null 2>&1"
    )

    if chmod_result ~= 0 and chmod_result ~= true then
        os.remove(temp_path)
        return nil, "cannot protect router ID file"
    end

    local rename_ok, rename_error =
        os.rename(temp_path, ROUTER_DEVICE_ID_PATH)

    if not rename_ok then
        os.remove(temp_path)

        current = read_identity_file(ROUTER_DEVICE_ID_PATH)

        if valid_device_id(current) then
            return current
        end

        return nil, "cannot save router ID: " ..
            tostring(rename_error)
    end

    return device_id
end


local function get_router_subscription_identity()
    if identity_cache then
        return identity_cache
    end

    local device_id, id_error = get_device_id()

    if not device_id then
        return nil, id_error
    end

    local wget_pipe = io.popen(
        "/usr/bin/wget --version 2>/dev/null",
        "r"
    )

    local wget_first_line = ""

    if wget_pipe then
        wget_first_line = wget_pipe:read("*l") or ""
        wget_pipe:close()
    end

    local wget_version =
        wget_first_line:match("^GNU Wget%s+(.+)$")

    local user_agent = "Wget"

    if wget_version and trim(wget_version) ~= "" then
        user_agent = "Wget/" .. trim(wget_version)
    end

    local os_version = "unknown"
    local release_file = io.open("/etc/openwrt_release", "r")

    if release_file then
        for line in release_file:lines() do
            local value = line:match("^DISTRIB_RELEASE=(.*)$")

            if value then
                value = value:gsub("^['\"]", "")
                value = value:gsub("['\"]$", "")
                value = trim(value)

                if value ~= "" then
                    os_version = value
                    break
                end
            end
        end

        release_file:close()
    end

    local model = read_identity_file("/tmp/sysinfo/model")

    if not model or model == "" then
        model = "OpenWrt device"
    end

    model = model:gsub("[\r\n]", " ")

    identity_cache = {
        user_agent = user_agent,
        hwid = device_id,
        device_os = "OpenWrt",
        os_version = os_version,
        model = model
    }

    print(
        "xray_extd: subscription identity initialized" ..
        " os=" .. os_version ..
        " model=" .. model ..
        " user_agent=" .. user_agent
    )

    return identity_cache
end


return {
    get = get_router_subscription_identity
}