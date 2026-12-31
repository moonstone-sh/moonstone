local moon = require("moonstone")
for _, path in ipairs({ "apps/api", "apps/worker" }) do
  local child = moon.project_at(path)
  local ok, result = pcall(child.sync, child, { locked = true })
  if not ok then
    io.stderr:write("Failed: moon -C ", path, " sync --locked\n", tostring(result), "\n")
    os.exit(1)
  end
end
