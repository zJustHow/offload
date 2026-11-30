import Foundation

/// How well the presets (`IntentPreset`) are matched: screens and notifications written apart from the presets' own
/// samples, each with the preset it calls for or none, scored with an embedder and weights.
public enum IntentPresetEval {
    public struct Case: Sendable {
        public var origin: String
        public var app: String
        public var text: String
        /// The preset it calls for; nil when none should be offered.
        public var expected: String?
    }

    public struct Result: Sendable {
        public var testCase: Case
        /// Best first, every preset for the origin.
        public var matches: [IntentPreset.Match]
        public var offered: String? { matches.first.flatMap { $0.score >= minScore ? $0.preset : nil } }
        var minScore: Double
    }

    public struct Report: Sendable {
        public var results: [Result]
        public var positives: Int { results.filter { $0.testCase.expected != nil }.count }
        public var negatives: Int { results.count - positives }
        /// Cases calling for a preset that got it first.
        public var right: Int { results.filter { $0.testCase.expected != nil && $0.offered == $0.testCase.expected }.count }
        /// Cases calling for a preset that got another one first.
        public var wrong: Int { results.filter { $0.testCase.expected != nil && $0.offered != nil && $0.offered != $0.testCase.expected }.count }
        /// Cases calling for none that got one.
        public var falseOffers: Int { results.filter { $0.testCase.expected == nil && $0.offered != nil }.count }
        public var missed: Int { positives - right - wrong }
    }

    /// Scores every case with `embedder` and `weights`.
    public static func run(embedder: Embedder, weights: IntentPreset.Weights = .init(), cases: [Case] = cases) async throws -> Report {
        let store = try KnowledgeStore(db: Database.inMemory())
        let retriever = IntentRetriever(store: store, embedder: embedder)
        retriever.presetWeights = weights
        var results: [Result] = []
        for c in cases {
            let q = IntentRetriever.Query(origin: c.origin, app: c.app, context: PIIScan.redact(c.text).text)
            let query = try? await embedder.embed([EpisodeContext.embeddable(q.context, origin: q.origin)]).first ?? nil
            let inputs = try await retriever.inputs(q, embedded: query != nil)
            let matches = await retriever.presetMatches(q, query: query, references: inputs.references)
            results.append(Result(testCase: c, matches: matches, minScore: weights.minScore))
        }
        return Report(results: results)
    }

    public static func format(_ r: Report) -> String {
        """
        cases          : \(r.positives) calling for a preset, \(r.negatives) calling for none
        right first    : \(r.right) of \(r.positives)
        another first  : \(r.wrong)
        none offered   : \(r.missed)
        offered wrongly: \(r.falseOffers) of \(r.negatives) calling for none
        """
    }

    // MARK: - Cases

    static func screen(_ app: String, _ expected: String?, _ text: String) -> Case { Case(origin: "screen", app: app, text: text, expected: expected) }
    static func notification(_ app: String, _ expected: String?, _ text: String) -> Case {
        Case(origin: "notification", app: app, text: text, expected: expected)
    }

    /// Screens as OCR reads them (sidebars, toolbars and all) and notifications, in English and Chinese.
    public static let cases: [Case] = [
        // Email
        screen("com.apple.mail", "reply-email", """
            Mailboxes\nInbox 24\nDrafts\nSent\nJunk\nTrash\nToday\nDavid Kim\nBudget for Q1\nHey, I updated the numbers.\nFrom: David Kim\nTo: Me\nSubject: Budget for Q1\nHi,\nI've updated the Q1 budget with the new hiring plan. Could you check the marketing line and tell me if 40k is realistic? I need to send it to finance tomorrow.\nThanks,\nDavid
            """),
        screen("com.google.Chrome", "reply-email", """
            Gmail\nCompose\nInbox 1,203\nStarred\nSnoozed\nSent\nRe: Apartment viewing on Saturday\nEmma Lopez <emma@lopezrealty.com>\nto me\nHi, the landlord can do a viewing on Saturday at 11 or Sunday at 2. Which one works better for you? Also, do you have a pet?\nReply\nForward
            """),
        screen("com.apple.mail", "reply-email", """
            收件箱\n已发送\n草稿\n垃圾邮件\n今天\n人事部\n入职材料补充\n发件人：人事部 刘老师\n收件人：我\n主题：入职材料补充\n你好，你的入职材料还缺学历证明扫描件和银行卡信息，请在本周五之前补齐，回复本邮件即可。\n谢谢
            """),
        screen("com.microsoft.edgemac", "reply-email", """
            QQ邮箱\n写信\n收信\n通讯录\n收件箱(5)\n星标邮件\n主题：Re: 论文修改意见\n发件人：陈教授\n同学你好，第三章的实验部分还需要补充对比实验，另外摘要写得太长了。你看什么时候方便来办公室讨论一下？\n回复  回复全部  转发
            """),
        notification("com.apple.mail", "reply-email", "from: Jordan Lee\nsubtitle: Re: Offsite planning\ntext: Can you confirm the headcount for the offsite by Wednesday? Reply when you can."),
        notification("com.apple.mail", "reply-email", "from: 张经理\nsubtitle: 主题：合同修改\ntext: 合同第五条我们做了修改，麻烦确认后回复邮件，谢谢。"),

        // Chat
        screen("com.tencent.xinWeChat", "reply-message", """
            微信\n聊天\n通讯录\n收藏\n文件传输助手\n王磊\n下午 3:12\n周六去爬山吗？天气预报说是晴天\n我们打算早上七点出发\n你要一起的话我开车来接你\n发送
            """),
        screen("com.tinyspeck.slackmacgap", "reply-message", """
            Acme Inc\nThreads\nMentions & reactions\nChannels\n# general\n# engineering\nDirect messages\nPriya Shah\nPriya Shah 10:42 AM\nHey, are you around? The staging deploy is failing on the migration step and I'm not sure if it's related to your change yesterday.\nMessage Priya Shah
            """),
        screen("com.apple.MobileSMS", "reply-message", """
            Messages\nMom\nYesterday 8:14 PM\nDid you get home safe?\nAlso are you coming for Christmas this year? Dad wants to know so he can book the cabin.\nRead 8:20 PM\niMessage
            """),
        screen("com.electron.lark", "reply-message", """
            飞书\n消息\n云文档\n日历\n产品讨论群\n赵敏 14:05\n@你 新版首页的设计稿出来了，你看下交互上有没有问题，今天下班前给个反馈哈\n已读 6\n发送给 产品讨论群
            """),
        notification("com.tencent.xinWeChat", "reply-message", "from: 李华\ntext: 明天的聚会你还来吗？我们定在七点"),
        notification("com.tinyspeck.slackmacgap", "reply-message", "from: Sam Rivera\ntext: do you have a minute to look at my PR? it's blocking the release"),

        // Forms
        screen("com.apple.Safari", "fill-form", """
            Book your test drive\nStep 2 of 3\nYour details\nFirst name\nLast name\nEmail address\nMobile phone\nPreferred dealership\nSelect an option\nPreferred date\nHow did you hear about us?\nBy submitting, you agree to be contacted.\nNext
            """),
        screen("com.google.Chrome", "fill-form", """
            Conference registration\nAttendee information\nFull name *\nCompany *\nJob title\nWork email *\nDietary requirements\nT-shirt size\nPlease enter a valid email address\nRegister now
            """),
        screen("com.apple.Safari", "fill-form", """
            在线预约挂号\n就诊人信息\n请输入就诊人姓名\n身份证号码 *\n手机号码 *\n请选择就诊科室\n请选择医生\n病情描述（选填）\n我已阅读并同意预约须知\n确认提交
            """),
        screen("com.google.Chrome", "fill-form", """
            实习生申请表\n基本信息\n姓名（必填）\n性别\n出生日期\n学校\n专业\n联系电话（必填）\n电子邮箱\n期望实习时间\n上传简历\n提交申请
            """),

        // Calendar
        screen("com.apple.mail", "add-calendar", """
            Inbox\nInvitation: Design review @ Thu Dec 4, 3pm - 4pm\nOrganizer: Lina Park\nWhen: Thursday, December 4, 3:00 PM – 4:00 PM\nWhere: Zoom\nJoin Zoom Meeting https://zoom.us/j/93822\nMeeting ID: 938 22 4410\nGoing?  Yes  No  Maybe
            """),
        screen("com.google.Chrome", "add-calendar", """
            Eventbrite\nAI Founders Meetup\nSaturday, December 13 · 6 - 9pm PST\nLocation: WeWork, 600 California St, San Francisco\nYou're going! Your order is confirmed.\nAdd to calendar\nView tickets
            """),
        screen("com.tencent.xinWeChat", "add-calendar", """
            微信\n部门通知群\n行政小周\n各位同事好，年终总结大会定于 12 月 19 日（周五）下午 2 点在 3 楼大会议室召开，请大家准时参会，无法参加的提前请假。\n收到\n发送
            """),
        screen("com.apple.mail", "add-calendar", """
            收件箱\n会议邀请：Q4 复盘会\n组织者：孙总\n时间：2026 年 12 月 10 日 14:00-16:00\n地点：腾讯会议 会议号 726-331-908\n议程：各部门 Q4 数据复盘、明年规划\n接受  暂定  拒绝
            """),
        notification("com.apple.iCal", "add-calendar", "from: Calendar\ntext: Invitation from Chris: Team lunch, Friday 12:30 PM at Nopa"),
        notification("com.tencent.meeting", "add-calendar", "from: 腾讯会议\ntext: 林晓邀请您参加会议：需求评审，时间 12月5日 10:00，会议号 512 778 309"),

        // Reminders
        screen("com.apple.Safari", "add-reminder", """
            Chase\nAccounts\nPay & transfer\nCredit card ...4421\nStatement balance $1,284.19\nMinimum payment due $35.00\nPayment due date Dec 21, 2026\nSet up autopay\nPay card
            """),
        screen("com.google.Chrome", "add-reminder", """
            Canvas\nDashboard\nCourses\nCalendar\nInbox\nCS 101\nProblem Set 6\nDue Dec 5 at 11:59pm\nPoints 100\nSubmitting a file upload\nLate submissions are accepted for 48 hours with a 20% penalty.\nStart assignment
            """),
        screen("com.apple.Safari", "add-reminder", """
            国家税务总局\n个人所得税\n2026 年度综合所得汇算\n办理时间：2027 年 3 月 1 日至 6 月 30 日\n逾期未办理将影响纳税信用\n立即办理
            """),
        notification("com.apple.MobileSMS", "add-reminder", "from: 95588\ntext: 您尾号 6621 的信用卡本期账单 3,412.50 元，到期还款日 12 月 22 日，请按时还款。"),
        notification("com.apple.MobileSMS", "add-reminder", "from: DMV\ntext: Your vehicle registration expires on 12/31. Renew online to avoid late fees."),

        // Notes
        screen("com.apple.Safari", "save-note", """
            NYT Cooking\nCrispy Gnocchi With Brussels Sprouts\nYield 4 servings\nTime 30 minutes\nIngredients\n1 pound shelf-stable gnocchi\n12 ounces Brussels sprouts\n3 tablespoons olive oil\nPreparation\nStep 1 Heat the oven to 450 degrees.\nStep 2 Toss the gnocchi and sprouts with oil.
            """),
        screen("com.google.Chrome", "save-note", """
            Reddit r/travel\nMy 10-day Portugal itinerary (tips inside)\nDays 1-3 Lisbon: Alfama, Belem, day trip to Sintra\nDays 4-5 Porto: Ribeira, port cellars\nDays 6-10 Algarve: Lagos, Benagil cave by kayak\nTip: buy the Lisboa Card\n482 comments  Share  Save
            """),
        screen("com.xingin.discover", "save-note", """
            小红书\n发现\n关注\n超详细！新手种多肉攻略\n1. 土：颗粒土和泥炭土 1:1\n2. 浇水：见干见湿，夏天少浇\n3. 光照：每天至少 4 小时\n4. 换盆：春秋最合适\n收藏 2.1万  评论 386
            """),
        screen("com.apple.Safari", "save-note", """
            下厨房\n家常可乐鸡翅\n用料\n鸡翅中 10 个\n可乐 一罐\n生抽 2 勺\n姜 3 片\n做法步骤\n1. 鸡翅两面划刀，冷水下锅焯水\n2. 煎至两面金黄\n3. 倒入可乐和生抽，大火收汁
            """),

        // Summaries
        screen("com.apple.Safari", "summarize", """
            The Atlantic\nTechnology\nThe Quiet Collapse of the Office Lunch\n12 min read\nFor decades, the office lunch was a ritual: a shared table, a shared break. Remote and hybrid work have dismantled it, and with it, an informal channel through which junior employees learned how their companies actually work. Interviews with more than forty managers suggest that
            """),
        screen("com.google.Chrome", "summarize", """
            arXiv\nComputer Science > Information Retrieval\nLearning to Rank from Implicit Feedback at Scale\nAbstract: Click logs are abundant but biased. We propose a counterfactual estimator that corrects position bias without randomization, and show on two industrial datasets that it improves NDCG by 4.1% over strong baselines. Our analysis further shows
            """),
        screen("com.tencent.xinWeChat", "summarize", """
            微信\n公众号文章\n深度｜大模型价格战之后，下一步拼什么？\n作者：科技观察\n发布于 2026-11-25\n过去一年，主流大模型的调用价格下降了九成以上。价格战让更多中小企业用得起大模型，但也压缩了厂商的利润空间。业内普遍认为，下一阶段的竞争将集中在应用落地、行业数据和服务能力上，其中
            """),
        screen("com.apple.Safari", "summarize", """
            知乎\n如何评价最新发布的城市更新政策？\n2,341 人赞同了该回答\n先说结论：这次政策的重点不是拆，而是改。和以往相比，有三个变化值得注意。第一，资金来源更多元，鼓励社会资本参与；第二，强调居民意愿，改造方案需要多数业主同意；第三，
            """),

        // None of them
        screen("com.microsoft.VSCode", nil, """
            EXPLORER\nSources\nOffloadCore\nAgents\nIntentRetriever.swift\nfunc rank(_ q: Query, rows: [Row]) -> Prediction {\nlet scored = rows.map { score($0) }\nreturn Prediction(candidates: scored.sorted())\n}\nPROBLEMS  OUTPUT  TERMINAL\nBuild succeeded
            """),
        screen("com.spotify.client", nil, """
            Home\nSearch\nYour Library\nLiked Songs\nDaily Mix 1\nNow playing\nBlinding Lights\nThe Weeknd\n2:13 / 3:20\nShuffle  Repeat  Queue\nRecently played\nDiscover Weekly
            """),
        screen("com.apple.Terminal", nil, """
            zjust@mac offload % swift build\nBuilding for debugging...\n[12/48] Compiling OffloadCore IntentRetriever.swift\nBuild complete! (8.21s)\nzjust@mac offload % git status\nOn branch main\nnothing to commit, working tree clean
            """),
        screen("com.microsoft.Excel", nil, """
            Home  Insert  Draw  Page Layout  Formulas  Data\nA1\nRegion  Q1  Q2  Q3  Q4\nNorth  1,204  1,388  1,402  1,519\nSouth  988  1,021  1,150  1,203\nEast  1,560  1,610  1,702  1,688\nTotal  =SUM(B2:B4)
            """),
        screen("com.apple.Photos", nil, """
            Library\nFor You\nPeople\nPlaces\nAlbums\nRecents\nFavorites\nNovember 2026\n214 Photos, 12 Videos\nShowing All Items
            """),
        screen("com.apple.Maps", nil, """
            Maps\nSearch Maps\nGuides\nRecents\nGolden Gate Park\nDirections\nDrive 18 min\nWalk 1 hr 5 min\nTransit 32 min\nTraffic is light
            """),
        screen("com.tencent.QQMusicMac", nil, """
            QQ音乐\n推荐\n乐馆\n我的音乐\n正在播放\n晴天\n周杰伦\n01:12 / 04:29\n播放列表\n每日推荐\n猜你喜欢
            """),
        screen("com.apple.systempreferences", nil, """
            System Settings\nWi-Fi\nBluetooth\nNetwork\nNotifications\nSound\nFocus\nScreen Time\nGeneral\nAppearance\nDisplays\nBrightness\nAutomatically adjust brightness\nTrue Tone\nNight Shift
            """),
        notification("com.apple.MobileSMS", nil, "from: 10690\ntext: 【某某银行】您的验证码为 482913，5 分钟内有效，请勿泄露。"),
        notification("com.spotify.client", nil, "from: Spotify\ntext: Your Wrapped 2026 is here. See your top songs of the year."),
    ]
}
