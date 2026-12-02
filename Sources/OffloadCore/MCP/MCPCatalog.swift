import Foundation

/// A remote MCP server Offload knows the address of, offered in Settings › Apps and `offload apps catalog`.
public struct MCPCatalogEntry: Sendable, Identifiable, Equatable {
    /// What connecting takes.
    public enum Access: Sendable, Equatable {
        /// Sign in in the browser; the server registers Offload itself.
        case signIn
        /// The server registers no apps: the user creates an OAuth app in `console` and enters its client ID.
        case ownClient(console: String)
        /// No sign-in.
        case open
    }

    public enum Category: String, CaseIterable, Sendable {
        case work, design, business, developer, research

        public var title: String {
            switch self {
            case .work: return "Work and projects"
            case .design: return "Design"
            case .business: return "Payments and customers"
            case .developer: return "Developer"
            case .research: return "Research and docs"
            }
        }
    }

    /// Short name for the command line (`offload apps add notion`).
    public let id: String
    /// The app's name, used as the connected app's name.
    public let name: String
    public let summary: String
    public let url: String
    public let category: Category
    public let access: Access

    /// Settings for connecting it.
    public func config() -> MCPServerConfig { .remote(name: name, url: url) }

    /// Whether `server` is this entry (the same address), whatever it is called.
    public func matches(_ server: MCPServerConfig) -> Bool { server.isRemote && server.signature == config().signature }
}

/// Well-known remote MCP servers. Each address was checked on 1 December 2026: it answered an MCP handshake, and for
/// those that need sign-in, Offload's discovery found the sign-in server and whether it registers apps itself.
/// GitHub was signed in to and used end to end; the others were not signed in to.
public enum MCPCatalog {
    public static let entries: [MCPCatalogEntry] = [
        // Work and projects
        .init(id: "linear", name: "Linear", summary: "Issues, projects and cycles", url: "https://mcp.linear.app/mcp", category: .work, access: .signIn),
        .init(id: "notion", name: "Notion", summary: "Pages, databases and search across your workspace", url: "https://mcp.notion.com/mcp", category: .work, access: .signIn),
        .init(id: "atlassian", name: "Atlassian", summary: "Jira issues and Confluence pages", url: "https://mcp.atlassian.com/v1/mcp", category: .work, access: .signIn),
        .init(id: "asana", name: "Asana", summary: "Tasks, projects and goals", url: "https://mcp.asana.com/v2/mcp", category: .work,
              access: .ownClient(console: "https://app.asana.com/0/my-apps")),
        .init(id: "monday", name: "monday.com", summary: "Boards, items and updates", url: "https://mcp.monday.com/mcp", category: .work, access: .signIn),
        .init(id: "box", name: "Box", summary: "Files and folders in Box", url: "https://mcp.box.com", category: .work,
              access: .ownClient(console: "https://app.box.com/developers/console")),
        .init(id: "zapier", name: "Zapier", summary: "Actions in thousands of apps, through your Zapier account", url: "https://mcp.zapier.com/api/mcp/mcp", category: .work, access: .signIn),
        // Design
        .init(id: "figma", name: "Figma", summary: "Designs, components and variables", url: "https://mcp.figma.com/mcp", category: .design, access: .signIn),
        .init(id: "canva", name: "Canva", summary: "Designs, folders and exports", url: "https://mcp.canva.com/mcp", category: .design, access: .signIn),
        .init(id: "webflow", name: "Webflow", summary: "Sites, pages and CMS collections", url: "https://mcp.webflow.com/mcp", category: .design, access: .signIn),
        // Payments and customers
        .init(id: "stripe", name: "Stripe", summary: "Customers, payments and invoices", url: "https://mcp.stripe.com", category: .business, access: .signIn),
        .init(id: "paypal", name: "PayPal", summary: "Invoices, orders and transactions", url: "https://mcp.paypal.com/mcp", category: .business, access: .signIn),
        .init(id: "hubspot", name: "HubSpot", summary: "Contacts, companies and deals", url: "https://mcp.hubspot.com", category: .business,
              access: .ownClient(console: "https://developers.hubspot.com")),
        .init(id: "intercom", name: "Intercom", summary: "Conversations and contacts", url: "https://mcp.intercom.com/mcp", category: .business, access: .signIn),
        // Developer
        .init(id: "github", name: "GitHub", summary: "Repositories, issues and pull requests", url: "https://api.githubcopilot.com/mcp/", category: .developer,
              access: .ownClient(console: "https://github.com/settings/applications/new")),
        .init(id: "sentry", name: "Sentry", summary: "Errors, issues and releases", url: "https://mcp.sentry.dev/mcp", category: .developer, access: .signIn),
        .init(id: "supabase", name: "Supabase", summary: "Projects, databases and edge functions", url: "https://mcp.supabase.com/mcp", category: .developer, access: .signIn),
        .init(id: "vercel", name: "Vercel", summary: "Projects, deployments and logs", url: "https://mcp.vercel.com", category: .developer, access: .signIn),
        .init(id: "netlify", name: "Netlify", summary: "Sites, deploys and forms", url: "https://netlify-mcp.netlify.app/mcp", category: .developer, access: .signIn),
        .init(id: "cloudflare", name: "Cloudflare", summary: "Workers, KV, R2 and D1 in your account", url: "https://bindings.mcp.cloudflare.com/mcp", category: .developer, access: .signIn),
        // Research and docs
        .init(id: "exa", name: "Exa", summary: "Web search and page contents", url: "https://mcp.exa.ai/mcp", category: .research, access: .open),
        .init(id: "deepwiki", name: "DeepWiki", summary: "Questions about public GitHub repositories", url: "https://mcp.deepwiki.com/mcp", category: .research, access: .open),
        .init(id: "context7", name: "Context7", summary: "Current documentation for code libraries", url: "https://mcp.context7.com/mcp", category: .research, access: .open),
        .init(id: "huggingface", name: "Hugging Face", summary: "Models, datasets, papers and Spaces", url: "https://huggingface.co/mcp", category: .research, access: .open),
        .init(id: "cloudflare-docs", name: "Cloudflare Docs", summary: "Search Cloudflare's documentation", url: "https://docs.mcp.cloudflare.com/mcp", category: .research, access: .open),
    ]

    /// The entry with this short name or app name (case does not matter).
    public static func entry(_ key: String) -> MCPCatalogEntry? {
        let wanted = key.lowercased()
        return entries.first { $0.id == wanted || $0.name.lowercased() == wanted }
    }

    /// The entries in `category`, in catalog order.
    public static func entries(in category: MCPCatalogEntry.Category) -> [MCPCatalogEntry] { entries.filter { $0.category == category } }
}
