-- Workspace slugs: a random unused animal, then animal-2, animal-3…
local M = {}

M.animals = {
  "albatross", "alpaca", "antelope", "armadillo", "axolotl", "badger", "barracuda", "bat", "beaver", "beetle",
  "bison", "bobcat", "buffalo", "camel", "capybara", "caracal", "caribou", "cheetah", "chipmunk", "cobra",
  "condor", "cougar", "coyote", "crane", "cricket", "crow", "dingo", "dolphin", "donkey", "dove",
  "dragonfly", "eagle", "egret", "elk", "emu", "falcon", "ferret", "finch", "firefly", "flamingo",
  "fox", "gazelle", "gecko", "gibbon", "giraffe", "goose", "gopher", "grouse", "hare", "hawk",
  "hedgehog", "heron", "hornet", "hyena", "ibex", "ibis", "iguana", "impala", "jackal", "jaguar",
  "kestrel", "kiwi", "koala", "lemming", "lemur", "leopard", "llama", "lobster", "lynx", "macaw",
  "magpie", "manatee", "mantis", "marmot", "marten", "meerkat", "mink", "mongoose", "moose", "narwhal",
  "newt", "ocelot", "octopus", "orca", "oriole", "osprey", "otter", "owl", "panda", "panther",
  "parrot", "pelican", "penguin", "pheasant", "puffin", "puma", "quail", "quokka", "rabbit", "raccoon",
  "raven", "robin", "salmon", "seal", "serval", "shrike", "skunk", "sloth", "sparrow", "squid",
  "starling", "stoat", "stork", "swift", "tapir", "tern", "toucan", "turtle", "viper", "vole",
  "walrus", "weasel", "wolf", "wombat", "wren", "yak", "zebra",
}

function M.pick(used)
  local free = {}
  for _, animal in ipairs(M.animals) do
    if not used[animal] then free[#free + 1] = animal end
  end
  if #free > 0 then return free[math.random(#free)] end
  local animal = M.animals[math.random(#M.animals)]
  for suffix = 2, 999 do
    local name = animal .. "-" .. suffix
    if not used[name] then return name end
  end
  return animal .. "-" .. os.time()
end

-- "Fix the login redirect!" -> "fix-the-login-redirect"
function M.slugify(text, limit)
  local slug = text:lower():gsub("[^%w]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
  if #slug > (limit or 40) then slug = slug:sub(1, limit or 40):gsub("%-[^%-]*$", "") end
  return slug
end

return M
