local dict = require("s2t.store.dictionary")
local log = require("s2t.util.log")

local M = {}

local PHONETIC_TERM_MAPPINGS = {
  ["派森"] = "Python",
  ["派桑"] = "Python",
  ["拍森"] = "Python",
  ["杰瓦"] = "Java",
  ["佳瓦"] = "Java",
  ["加瓦"] = "Java",
  ["贾瓦"] = "Java",
  ["杰斯"] = "JS",
  ["杰艾斯"] = "JS",
  ["西加加"] = "C++",
  ["西普拉斯"] = "C++",
  ["西夏普"] = "C#",
  ["西井"] = "C#",
  ["够"] = "Go",
  ["狗"] = "Go",
  ["锈"] = "Rust",
  ["拉斯特"] = "Rust",
  ["斯威夫特"] = "Swift",
  ["思维夫特"] = "Swift",
  ["科特林"] = "Kotlin",
  ["扣特林"] = "Kotlin",
  ["泰普斯克瑞普特"] = "TypeScript",
  ["泰斯"] = "TS",
  ["提艾斯"] = "TS",

  ["瑞艾克特"] = "React",
  ["瑞克特"] = "React",
  ["锐克特"] = "React",
  ["维尤"] = "Vue",
  ["威尤"] = "Vue",
  ["维优"] = "Vue",
  ["安古拉"] = "Angular",
  ["安格拉"] = "Angular",
  ["思维特"] = "Svelte",
  ["斯威特"] = "Svelte",
  ["耐克斯特"] = "Next",
  ["奈克斯特"] = "Next.js",
  ["纳克斯特"] = "Nuxt",
  ["努克斯特"] = "Nuxt.js",

  ["诺得"] = "Node",
  ["诺德"] = "Node.js",
  ["诺的杰斯"] = "Node.js",
  ["爱克斯普瑞斯"] = "Express",
  ["艾克斯普雷斯"] = "Express",
  ["扣啊"] = "Koa",
  ["科阿"] = "Koa",
  ["内斯特"] = "Nest",
  ["奈斯特"] = "NestJS",
  ["弹簧"] = "Spring",
  ["斯普林"] = "Spring",
  ["姜狗"] = "Django",
  ["将狗"] = "Django",
  ["弗拉斯克"] = "Flask",
  ["福拉斯克"] = "Flask",

  ["赛酷"] = "SQL",
  ["艾斯酷艾欧"] = "SQL",
  ["买艾斯酷艾欧"] = "MySQL",
  ["买赛酷"] = "MySQL",
  ["后格瑞"] = "PostgreSQL",
  ["波斯特格瑞"] = "PostgreSQL",
  ["蒙狗"] = "MongoDB",
  ["芒果"] = "MongoDB",
  ["瑞迪斯"] = "Redis",
  ["雷迪斯"] = "Redis",

  ["艾派爱"] = "API",
  ["诶批艾"] = "API",
  ["杰森"] = "JSON",
  ["贾森"] = "JSON",
  ["赫特梯皮"] = "HTTP",
  ["爱吃梯梯批"] = "HTTP",
  ["赫特梯皮艾斯"] = "HTTPS",
  ["艾杰克斯"] = "AJAX",
  ["阿贾克斯"] = "Ajax",
  ["瑞斯特"] = "REST",
  ["雷斯特"] = "REST",
  ["瑞斯特夫"] = "RESTful",
  ["格拉夫酷艾欧"] = "GraphQL",
  ["格拉夫"] = "GraphQL",

  ["给特"] = "Git",
  ["吉特"] = "Git",
  ["给特哈勃"] = "GitHub",
  ["吉特哈勃"] = "GitHub",
  ["给特拉勃"] = "GitLab",
  ["吉特拉勃"] = "GitLab",

  ["诶我爱斯"] = "AWS",
  ["阿里云"] = "Aliyun",
  ["阿祖尔"] = "Azure",
  ["阿朱儿"] = "Azure",
  ["谷歌云"] = "GCP",
  ["及西批"] = "GCP",

  ["诶爱"] = "AI",
  ["艾姆艾欧"] = "ML",
  ["买欧"] = "ML",
  ["迪艾欧"] = "DL",
  ["低欧"] = "DL",
  ["艾迪伊"] = "IDE",
  ["艾斯迪凯"] = "SDK",
  ["西迪凯"] = "CDK",
  ["西艾爱"] = "CI",
  ["西迪"] = "CD",
  ["道克"] = "Docker",
  ["多克"] = "Docker",
  ["库伯内提斯"] = "Kubernetes",
  ["K8S"] = "Kubernetes",
  ["凯八斯"] = "K8s",
}

local CASE_SENSITIVE_TERMS = {
  "JavaScript",
  "TypeScript",
  "GitHub",
  "GitLab",
  "MySQL",
  "PostgreSQL",
  "MongoDB",
  "Redis",
  "GraphQL",
  "RESTful",
  "OAuth",
  "JWT",
  "DOM",
  "HTML",
  "CSS",
  "npm",
  "yarn",
  "pnpm",
  "webpack",
  "Vite",
  "ESLint",
  "Prettier",
  "Jest",
  "Mocha",
  "Cypress",
  "iOS",
  "macOS",
  "API",
  "SDK",
  "CDN",
  "DNS",
  "HTTP",
  "HTTPS",
  "TCP",
  "UDP",
  "IP",
  "URL",
  "URI",
  "JSON",
  "XML",
  "YAML",
  "SQL",
  "NoSQL",
  "ORM",
  "MVC",
  "SPA",
  "SSR",
  "SSG",
  "PWA",
  "CLI",
  "GUI",
  "IDE",
  "VS Code",
  "IntelliJ",
  "WebStorm",
  "PyCharm",
}

local function esc_v(s)
  return (s or ""):gsub("\\", "\\\\")
end

local function sub(text, pattern, replacement)
  return vim.fn.substitute(text, pattern, replacement, "g")
end

local function correct_common_patterns(text)
  local out = text
  out = sub(out, [[\v点杰[斯艾]斯?]], ".js")
  out = sub(out, [[\v点提艾斯]], ".ts")
  out = sub(out, [[\v点杰艾斯艾克斯]], ".jsx")
  out = sub(out, [[\v点提艾斯艾克斯]], ".tsx")

  out = sub(out, [[\v维(尤|优)三]], "Vue 3")
  out = sub(out, [[\v维(尤|优)二]], "Vue 2")
  out = sub(out, [[\v瑞[艾克]{2,3}特十八]], "React 18")
  out = sub(out, [[\v诺(得|德)十六]], "Node 16")

  out = sub(out, [[\v艾斯六]], "ES6")
  out = sub(out, [[\v艾斯五]], "ES5")
  out = sub(out, [[\v诶吃梯梯买欧五]], "HTML5")
  out = sub(out, [[\v西艾斯艾斯三]], "CSS3")

  return out
end

function M.detect_programming_content(text)
  local keywords = {
    "代码",
    "函数",
    "变量",
    "类",
    "接口",
    "方法",
    "参数",
    "返回",
    "调用",
    "实现",
    "继承",
    "开发",
    "编程",
    "程序",
    "项目",
    "框架",
    "库",
    "模块",
    "依赖",
    "版本",
    "前端",
    "后端",
    "数据库",
    "服务器",
    "客户端",
    "测试",
    "调试",
    "部署",
    "发布",
    "构建",
    "编译",
    "打包",
    "api",
    "sdk",
    "http",
    "json",
    "sql",
    "git",
    "docker",
    "派森",
    "杰瓦",
    "瑞艾克特",
    "维尤",
    "诺得",
  }

  local lower = (text or ""):lower()
  for _, k in ipairs(keywords) do
    if lower:find(k, 1, true) then
      return true
    end
  end
  return false
end

function M.correct(text)
  local out = text or ""

  local custom = dict.get_mappings()
  for wrong, correct in pairs(custom) do
    out = sub(out, "\\c\\V" .. esc_v(wrong), correct)
  end

  for wrong, correct in pairs(PHONETIC_TERM_MAPPINGS) do
    out = sub(out, "\\c\\V" .. esc_v(wrong), correct)
  end

  for _, term in ipairs(CASE_SENSITIVE_TERMS) do
    out = sub(out, "\\c\\<\\V" .. esc_v(term) .. "\\>", term)
  end

  out = correct_common_patterns(out)

  log.debug("Terms", "corrected", { changed = out ~= (text or "") })
  return out
end

return M

