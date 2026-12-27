-- The welcome screen: a dragon and the keys to get going.
local M = {}

local namespace = vim.api.nvim_create_namespace("avi-welcome")
local art = {
  [[                               _                                         ]],
  [[                            ==(W{==========-      /===-                  ]],
  [[                              ||  (.--.)         /===-_---~~~~~~~~~------____]],
  [[                              | \_,|**|,__      |===-~___                _,-' `]],
  [[                 -==\\        `\ ' `--'   ),    `//~\\   ~~~~`---.___.-~~]],
  [[             ______-==|        /`\_. .__/\ \    | |  \\           _-~`   ]],
  [[       __--~~~  ,-/-==\\      (   | .  |~~~~|   | |   `\        ,'       ]],
  [[    _-~       /'    |  \\     )__/==0==-\<>/   / /      \      /         ]],
  [[  .'        /       |   \\      /~\___/~~\/  /' /        \   /'          ]],
  [[ /  ____  /         |    \`\.__/-~~   \  |_/'  /          \/'            ]],
  [[/-'~    ~~~~~---__  |     ~-/~         ( )   /'        _--~`             ]],
  [[                  \_|      /        _) | ;  ),   __--~~                  ]],
  [[                    '~~--_/      _-~/- |/ \   '-~ \                      ]],
  [[                   {\__--_/}    / \\_>-|)<__\      \                     ]],
  [[                   /'   (_/  _-~  | |__>--<__|      |                    ]],
  [[                  |   _/) )-~     | |__>--<__|      |                    ]],
  [[                  / /~ ,_/       / /__>---<__/      |                    ]],
  [[                 o-o _//        /-~_>---<__-~      /                     ]],
  [[                 (^(~          /~_>---<__-      _-~                      ]],
  [[                ,/|           /__>--<__/     _-~                         ]],
  [[             ,//('(          |__>--<__|     /                  .----_    ]],
  [[            ( ( '))          |__>--<__|    |                 /' _---_~\  ]],
  [[         `-)) )) (           |__>--<__|    |               /'  /     ~\`\]],
  [[        ,/,'//( (             \__>--<__\    \            /'  //        ||]],
  [[      ,( ( ((, ))              ~-__>--<_~-_  ~--____---~' _/'/        /']],
  [[    `~/  )` ) ,/|                 ~-_~>--<_/-__       __-~ _/         ]],
  [[  ._-~//( )/ )) `                    ~~-'_/_/ /~~~~~~~__--~           ]],
  [[   ;'( ')/ ,)(                              ~~~~~~~~~~                ]],
  [[  ' ') '( (/                                                         ]],
  [[    '   '  `                                                         ]],
}

-- Draw into `buffer` for a window of the given size. `entries` are
-- { key, label } pairs. The art is left out when it does not fit.
function M.draw(buffer, width, height, entries)
  local lines, marks = {}, {}
  local function add(text, group, from)
    lines[#lines + 1] = text
    if group then marks[#marks + 1] = { #lines - 1, from or 0, group } end
  end
  local art_width = 0
  for _, line in ipairs(art) do art_width = math.max(art_width, vim.fn.strdisplaywidth(line)) end
  local spaced = height >= #art + 2 * #entries + 4
  local with_art = width >= art_width + 2 and height >= #art + #entries + 4
  add("")
  if with_art then
    local pad = string.rep(" ", math.floor((width - art_width) / 2))
    for _, line in ipairs(art) do add(pad .. line, "AviAccent") end
    add("")
  else
    add(string.rep(" ", math.max(2, math.floor((width - 3) / 2))) .. "avi", "AviTitle")
    add("")
  end
  local menu_width = math.min(44, math.max(24, width - 4))
  local pad = string.rep(" ", math.max(2, math.floor((width - menu_width) / 2)))
  for _, entry in ipairs(entries) do
    local key, label = entry[1], entry[2]
    local text = pad .. label .. string.rep(" ", math.max(2, menu_width - vim.fn.strdisplaywidth(label) - #key))
    add(text .. key, "AviAccent", #text)
    if spaced then add("") end
  end
  vim.bo[buffer].modifiable = true
  vim.api.nvim_buf_set_lines(buffer, 0, -1, false, lines)
  vim.bo[buffer].modifiable = false
  vim.api.nvim_buf_clear_namespace(buffer, namespace, 0, -1)
  for _, mark in ipairs(marks) do
    vim.api.nvim_buf_set_extmark(buffer, namespace, mark[1], mark[2], { end_col = #lines[mark[1] + 1], hl_group = mark[3] })
  end
end

return M
