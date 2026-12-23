//! soul 粘贴板的 MCP 适配程序（stdio）。
//!
//! 只做一件事：把 MCP 工具调用换成一次应用 CLI 调用，再把 JSON 结果原样返回。
//! 业务实现与真实状态在应用里（macOS 是 Swift，Windows 是 Rust），这里不重复实现，
//! 也不启动后台引擎。工具名与参数在 macOS / Windows 两端保持一致。
//!
//! 十一个工具：soulclip_status / list / search / get / put / pin / delete /
//! clear / pause / resume / open。写操作：put、pin、delete、clear、pause、resume。

use std::io::Write;
use std::path::PathBuf;
use std::process::{Command, Stdio};

use rmcp::handler::server::router::tool::ToolRouter;
use rmcp::handler::server::wrapper::Parameters;
use rmcp::schemars::JsonSchema;
use rmcp::{tool, tool_handler, tool_router, ServerHandler, ServiceExt};
use serde::Deserialize;

const CLI_NAME: &str = "soul-clip-cli";

fn requested(flag: &str) -> bool {
    std::env::args().skip(1).any(|arg| arg == flag)
}

#[derive(Clone)]
struct Server {
    tool_router: ToolRouter<Self>,
}

#[derive(Debug, Deserialize, JsonSchema)]
struct EmptyArgs {}

#[derive(Debug, Deserialize, JsonSchema)]
struct ListArgs {
    /// 最多返回多少条（1–500）；不传用 CLI 默认值
    limit: Option<u32>,
    /// 跳过前多少条；默认 0
    offset: Option<u32>,
    /// text | rich | rtf | html | image | file
    kind: Option<String>,
}

#[derive(Debug, Deserialize, JsonSchema)]
struct SearchArgs {
    /// 搜索内容、来源应用名；中文和英文都按子串匹配
    query: String,
    /// 最多返回多少条（1–500）
    limit: Option<u32>,
    /// text | rich | rtf | html | image | file
    kind: Option<String>,
}

#[derive(Debug, Deserialize, JsonSchema)]
struct IdArgs {
    /// 条目 id
    id: i64,
}

#[derive(Debug, Deserialize, JsonSchema)]
struct PinArgs {
    /// 条目 id
    id: i64,
    /// true 固定、false 取消固定；默认 true
    pinned: Option<bool>,
}

#[derive(Debug, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
struct PutArgs {
    /// 要写入剪贴板的文本；与 filePath 二选一
    text: Option<String>,
    /// 要写入剪贴板的文件路径；与 text 二选一
    file_path: Option<String>,
    /// 写入后唤起面板并选中新条目；默认 false
    reveal: Option<bool>,
}

#[derive(Debug, Deserialize, JsonSchema)]
struct ClearArgs {
    /// 必须显式为 true；false 时不删除任何内容
    confirm: bool,
}

#[derive(Debug, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
struct PauseArgs {
    /// 暂停分钟数（默认 15）；与 untilRestart 二选一
    minutes: Option<u32>,
    /// 暂停直到 GUI 重启；默认 false
    until_restart: Option<bool>,
}

#[derive(Debug, Deserialize, JsonSchema)]
struct OpenArgs {
    /// 可选：打开面板后预填的搜索词
    query: Option<String>,
}

impl Server {
    fn new() -> Self {
        Self {
            tool_router: Self::tool_router(),
        }
    }
}

fn flag_strings(flag: &str, value: &str) -> Vec<String> {
    vec![flag.to_string(), value.to_string()]
}

#[tool_router]
impl Server {
    #[tool(
        name = "soulclip_status",
        description = "soul 粘贴板的状态：版本、条目数、是否暂停、数据目录、快捷键、容量与隐私状态。只读。"
    )]
    async fn soulclip_status(&self, Parameters(_): Parameters<EmptyArgs>) -> Result<String, String> {
        call_cli(&["status".to_string()], None)
    }

    #[tool(
        name = "soulclip_list",
        description = "列出最近的剪贴板记录（固定项在前），可按类型过滤。只读；需要完整内容用 soulclip_get。"
    )]
    async fn soulclip_list(&self, Parameters(args): Parameters<ListArgs>) -> Result<String, String> {
        let mut argv = vec!["list".to_string()];
        if let Some(limit) = args.limit {
            if !(1..=500).contains(&limit) {
                return Err("limit 必须在 1–500 之间".to_string());
            }
            argv.extend(flag_strings("--limit", &limit.to_string()));
        }
        if let Some(offset) = args.offset {
            argv.extend(flag_strings("--offset", &offset.to_string()));
        }
        if let Some(kind) = args.kind {
            argv.extend(flag_strings("--kind", &kind));
        }
        call_cli(&argv, None)
    }

    #[tool(
        name = "soulclip_search",
        description = "按内容与来源应用名搜索剪贴板历史，返回摘要列表。只读。"
    )]
    async fn soulclip_search(&self, Parameters(args): Parameters<SearchArgs>) -> Result<String, String> {
        let query = args.query.trim();
        if query.is_empty() {
            return Err("query 不能为空".to_string());
        }
        let mut argv = vec!["search".to_string(), query.to_string()];
        if let Some(limit) = args.limit {
            if !(1..=500).contains(&limit) {
                return Err("limit 必须在 1–500 之间".to_string());
            }
            argv.extend(flag_strings("--limit", &limit.to_string()));
        }
        if let Some(kind) = args.kind {
            argv.extend(flag_strings("--kind", &kind));
        }
        call_cli(&argv, None)
    }

    #[tool(
        name = "soulclip_get",
        description = "读取一条完整记录：文本/富文本内容、文件路径、图片与缩略图路径。只读。"
    )]
    async fn soulclip_get(&self, Parameters(args): Parameters<IdArgs>) -> Result<String, String> {
        call_cli(&["get".to_string(), args.id.to_string()], None)
    }

    #[tool(
        name = "soulclip_put",
        description = "写操作：把一段文本或一个文件路径写进系统剪贴板并记入历史。text 与 filePath 二选一；reveal=true 时唤起面板并选中新条目。"
    )]
    async fn soulclip_put(&self, Parameters(args): Parameters<PutArgs>) -> Result<String, String> {
        let has_text = args.text.is_some();
        let has_file = args.file_path.as_ref().is_some_and(|value| !value.trim().is_empty());
        if has_text == has_file {
            return Err("put 需要且只能给出 text 或 filePath 之一".to_string());
        }
        let reveal = args.reveal.unwrap_or(false);
        if let Some(text) = args.text {
            if text.is_empty() {
                return Err("text 不能为空".to_string());
            }
            let mut argv = vec!["put".to_string(), "--stdin".to_string()];
            if reveal {
                argv.push("--reveal".to_string());
            }
            call_cli(&argv, Some(&text))
        } else {
            let path = args.file_path.unwrap_or_default();
            let mut argv = vec!["put".to_string(), "--file".to_string(), path];
            if reveal {
                argv.push("--reveal".to_string());
            }
            call_cli(&argv, None)
        }
    }

    #[tool(
        name = "soulclip_pin",
        description = "写操作：固定或取消固定一条记录；固定项不会自动淘汰，也不会被 clear 删除。"
    )]
    async fn soulclip_pin(&self, Parameters(args): Parameters<PinArgs>) -> Result<String, String> {
        let command = if args.pinned.unwrap_or(true) {
            "pin"
        } else {
            "unpin"
        };
        call_cli(&[command.to_string(), args.id.to_string()], None)
    }

    #[tool(name = "soulclip_delete", description = "写操作：删除一条记录，同时删除其图片与缩略图文件。")]
    async fn soulclip_delete(&self, Parameters(args): Parameters<IdArgs>) -> Result<String, String> {
        call_cli(&["delete".to_string(), args.id.to_string()], None)
    }

    #[tool(
        name = "soulclip_clear",
        description = "写操作：清空全部未固定记录，固定项永远保留。confirm 必须为 true，否则不删除任何内容。"
    )]
    async fn soulclip_clear(&self, Parameters(args): Parameters<ClearArgs>) -> Result<String, String> {
        if !args.confirm {
            return Err("clear 必须带 confirm: true；本次没有删除任何内容".to_string());
        }
        call_cli(&["clear".to_string(), "--yes".to_string()], None)
    }

    #[tool(
        name = "soulclip_pause",
        description = "写操作：暂停记录；minutes 为分钟数（默认 15），untilRestart=true 表示暂停到 GUI 重启。"
    )]
    async fn soulclip_pause(&self, Parameters(args): Parameters<PauseArgs>) -> Result<String, String> {
        if args.until_restart.unwrap_or(false) && args.minutes.is_some() {
            return Err("minutes 与 untilRestart 只能给一个".to_string());
        }
        let mut argv = vec!["pause".to_string()];
        if args.until_restart.unwrap_or(false) {
            argv.push("--until-restart".to_string());
        } else if let Some(minutes) = args.minutes {
            if !(1..=10080).contains(&minutes) {
                return Err("minutes 必须在 1–10080 之间".to_string());
            }
            argv.extend(flag_strings("--for", &format!("{minutes}m")));
        }
        call_cli(&argv, None)
    }

    #[tool(name = "soulclip_resume", description = "写操作：恢复记录。")]
    async fn soulclip_resume(&self, Parameters(_): Parameters<EmptyArgs>) -> Result<String, String> {
        call_cli(&["resume".to_string()], None)
    }

    #[tool(
        name = "soulclip_open",
        description = "唤起 soul 粘贴板面板，可选预填搜索词；不修改历史。"
    )]
    async fn soulclip_open(&self, Parameters(args): Parameters<OpenArgs>) -> Result<String, String> {
        let mut argv = vec!["open".to_string()];
        if let Some(query) = args.query {
            argv.extend(flag_strings("--query", &query));
        }
        call_cli(&argv, None)
    }
}

#[tool_handler(router = self.tool_router)]
impl ServerHandler for Server {}

/// CLI 路径：打包后与适配程序同目录；开发时可用 SOUL_CLIP_CLI 覆盖，或回退到仓库内构建产物。
fn cli_path() -> Result<PathBuf, String> {
    if let Ok(value) = std::env::var("SOUL_CLIP_CLI") {
        if !value.trim().is_empty() {
            return Ok(PathBuf::from(value));
        }
    }
    let exe = std::env::current_exe().map_err(|error| format!("取自身路径失败：{error}"))?;
    let dir = exe
        .parent()
        .ok_or_else(|| "取自身目录失败".to_string())?
        .to_path_buf();
    #[cfg(windows)]
    let sibling = dir.join(format!("{CLI_NAME}.exe"));
    #[cfg(not(windows))]
    let sibling = dir.join(CLI_NAME);
    if sibling.exists() {
        return Ok(sibling);
    }

    #[cfg(windows)]
    {
        let project = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .map(PathBuf::from)
            .unwrap_or_default();
        let dev = project.join("windows/target/release").join(format!("{CLI_NAME}.exe"));
        if dev.exists() {
            return Ok(dev);
        }
    }
    #[cfg(target_os = "macos")]
    {
        let project = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .map(PathBuf::from)
            .unwrap_or_default();
        for candidate in [
            project.join("macos/.build/release").join(CLI_NAME),
            project.join("macos/build/SoulClip.app/Contents/MacOS").join(CLI_NAME),
            project.join("build/SoulClip.app/Contents/MacOS").join(CLI_NAME),
        ] {
            if candidate.exists() {
                return Ok(candidate);
            }
        }
    }
    Ok(sibling)
}

fn call_cli(args: &[String], stdin_text: Option<&str>) -> Result<String, String> {
    let path = cli_path()?;
    if !path.exists() {
        return Err(format!(
            "找不到应用 CLI：{}。先运行项目的构建命令，或设置 SOUL_CLIP_CLI",
            path.display()
        ));
    }
    let mut command = Command::new(&path);
    command.args(args).arg("--json");
    command.stdout(Stdio::piped()).stderr(Stdio::piped());
    if stdin_text.is_some() {
        command.stdin(Stdio::piped());
    } else {
        command.stdin(Stdio::null());
    }
    let mut child = command
        .spawn()
        .map_err(|error| format!("启动 {} 失败：{error}", path.display()))?;
    if let Some(text) = stdin_text {
        if let Some(mut stdin) = child.stdin.take() {
            stdin
                .write_all(text.as_bytes())
                .map_err(|error| format!("写入 CLI stdin 失败：{error}"))?;
        }
    }
    let output = child
        .wait_with_output()
        .map_err(|error| format!("等待 {} 失败：{error}", path.display()))?;
    let stdout = String::from_utf8_lossy(&output.stdout).trim().to_string();
    if !output.status.success() {
        if !stdout.is_empty() {
            return Err(stdout);
        }
        let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
        return Err(if stderr.is_empty() {
            format!("{} 退出码 {:?}", path.display(), output.status.code())
        } else {
            stderr
        });
    }
    serde_json::from_str::<serde_json::Value>(&stdout)
        .map_err(|error| format!("CLI 输出不是 JSON：{error}"))?;
    Ok(stdout)
}

fn print_declaration() -> i32 {
    let tools: Vec<serde_json::Value> = Server::new()
        .tool_router
        .list_all()
        .iter()
        .map(|tool| {
            serde_json::json!({
                "name": tool.name,
                "description": tool.description,
                "inputSchema": tool.input_schema,
            })
        })
        .collect();
    match serde_json::to_string_pretty(&tools) {
        Ok(text) => {
            println!("{text}");
            0
        }
        Err(error) => {
            eprintln!("[mcp] 工具声明序列化失败：{error}");
            1
        }
    }
}

fn main() {
    if requested("--mcp-list") {
        std::process::exit(print_declaration());
    }
    if !requested("--mcp-stdio") {
        eprintln!("[mcp] 用法：soul-clip-mcp --mcp-stdio | --mcp-list");
        std::process::exit(2);
    }

    let runtime = match tokio::runtime::Builder::new_multi_thread().enable_all().build() {
        Ok(runtime) => runtime,
        Err(error) => {
            eprintln!("[mcp] 建 tokio runtime 失败：{error}");
            std::process::exit(1);
        }
    };
    let code = runtime.block_on(async move {
        let service = match Server::new().serve(rmcp::transport::stdio()).await {
            Ok(service) => service,
            Err(error) => {
                eprintln!("[mcp] 握手失败：{error}");
                return 1;
            }
        };
        match service.waiting().await {
            Ok(_) => 0,
            Err(error) => {
                eprintln!("[mcp] 服务异常结束：{error}");
                1
            }
        }
    });
    std::process::exit(code);
}
