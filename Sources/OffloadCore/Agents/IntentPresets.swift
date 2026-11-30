import Accelerate
import Foundation

/// Requests most people make about what is on their screen or in a notification (reply to this email, fill in this
/// form, add this to the calendar...), for before the user's own log can suggest anything. They are not the user's
/// cases: they are kept apart from `episodes`, never shown to a model as the user's history, never taught to the
/// learned weights, and never answer without the model (`IntentRetriever.Prediction.presets`). Once the user sends
/// one, it is a case of their own like any other.
///
/// A preset matches by sample contexts written for it (embedded like a case's, centered on the everyday messages),
/// by words its contexts typically show, and by the front app.
public struct IntentPreset: Sendable, Identifiable {
    public enum Language: String, Sendable { case en, zh }

    public var id: String
    public var kind: NotificationIntent.Kind
    public var task: [Language: String]
    /// "screen", "notification", or both.
    public var origins: Set<String>
    /// Bundle identifiers, or their prefixes, of apps where it is the usual request.
    public var apps: [String]
    /// Lowercase words its contexts typically show. Latin ones match whole words; Chinese ones anywhere.
    public var keywords: [String]
    /// Sample contexts, written as screen text or a notification's message.
    public var examples: [String]

    public func task(in language: Language) -> String { task[language] ?? task[.en] ?? "" }

    /// How much a context looks like one this preset is for.
    public struct Match: Sendable, Equatable {
        public var preset: String
        /// Centered cosine of the closest sample context less the closest unrelated sample's; nil when there are no
        /// vectors to compare.
        public var cosine: Double?
        public var keywords: Int
        public var app: Bool
        public var score: Double
    }

    /// Weights of a match's parts, and the score a match needs.
    public struct Weights: Sendable {
        /// How much closer than the closest unrelated sample (`IntentPreset.unrelated`) the closest sample must be for
        /// the resemblance to count at all, and to count fully, in centered cosine.
        public var denseFloor = 0.05, denseFull = 0.25
        public var denseWeight = 0.7, keywordWeight = 0.3, appWeight = 0.15
        /// Distinct keywords counting fully.
        public var keywordsFull = 3
        /// On the bundled cases (`IntentPresetEval`, `offload episodes presets`): EmbeddingGemma 32 of 35 right, none
        /// wrong, none of 10 offered wrongly; `AppleContextualEmbedder` 30, 1 wrong, none of 10; words and app alone
        /// (hashing) 20, none wrong, none of 10.
        public var minScore = 0.5
        public init() {}
    }

    /// Scores `context` from `app`. `cosine` is the closest sample context's centered cosine less the closest
    /// unrelated one's, if vectors could be compared.
    func match(context: String, app: String, cosine: Double?, weights w: Weights) -> Match {
        let hits = Self.keywordHits(keywords, in: context.lowercased())
        let onApp = !app.isEmpty && apps.contains { app == $0 || app.hasPrefix($0 + ".") || ($0.hasSuffix(".") && app.hasPrefix($0)) }
        let words = w.keywordWeight * min(1, Double(hits) / Double(w.keywordsFull)) + (onApp ? w.appWeight : 0)
        let score: Double
        if let cosine {
            score = w.denseWeight * min(1, max(0, (cosine - w.denseFloor) / (w.denseFull - w.denseFloor))) + words
        } else {
            // No vectors (the embedder is down, or has no space for this language): the words and the app, scaled
            // to the whole, decide alone.
            score = words / (w.keywordWeight + w.appWeight)
        }
        return Match(preset: id, cosine: cosine, keywords: hits, app: onApp, score: score)
    }

    static func keywordHits(_ keywords: [String], in text: String) -> Int {
        keywords.filter { k in
            guard k.unicodeScalars.allSatisfy(\.isASCII) else { return text.contains(k) }
            var from = text.startIndex
            while let r = text.range(of: k, range: from..<text.endIndex) {
                let before = r.lowerBound == text.startIndex ? nil : text[text.index(before: r.lowerBound)]
                let after = r.upperBound == text.endIndex ? nil : text[r.upperBound]
                if !(before?.isLetter ?? false) && !(after?.isLetter ?? false) { return true }
                from = r.upperBound
            }
            return false
        }.count
    }

    /// The language to word a preset in: the user's own, by the requests they sent (three or more), else the context's,
    /// else the system's.
    static func language(context: String, requests: [String]) -> Language {
        let recent = requests.prefix(20).compactMap { TextLanguage.detect($0) }
        if recent.count >= 3 {
            let zh = recent.filter { $0 == .simplifiedChinese || $0 == .traditionalChinese }.count
            return zh * 2 > recent.count ? .zh : .en
        }
        if let l = TextLanguage.detect(context) { return l == .simplifiedChinese || l == .traditionalChinese ? .zh : .en }
        return Locale.preferredLanguages.first?.hasPrefix("zh") == true ? .zh : .en
    }
}

extension IntentPreset {
    /// Screens and notifications no preset is for: what a context must resemble a preset's samples more than, for the
    /// preset to count. Embedders differ in how alike unrelated texts look (centered cosines of 0.1 on one, 0.6 on
    /// another), so a preset's resemblance is measured against these rather than against a fixed number.
    public static let unrelated: [String: [String]] = [
        "screen": [
            "Xcode\nProduct  Debug  Source Control\nBuild Succeeded\nAppDelegate.swift\nfunc application(_ application: UIApplication) -> Bool {\nreturn true\n}\nNo Issues",
            "Finder\nFavorites\nRecents\nApplications\nDesktop\nDocuments\nDownloads\nName  Date Modified  Size  Kind\nScreenshot 2026-11-28.png\nInvoice.pdf\nProject folder",
            "YouTube\nHome\nShorts\nSubscriptions\nUp next\nAutoplay\n1.2M views  3 days ago\nSubscribe\nLike  Share  Download\nComments 4,812",
            "Activity Monitor\nCPU  Memory  Energy  Disk  Network\nProcess Name  % CPU  CPU Time  Threads\nWindowServer  12.4\nkernel_task  6.1\nSafari  3.2",
            "Stocks\nAAPL  231.40  +1.2%\nNVDA  142.88  -0.8%\nTSLA  351.02  +3.4%\n1D  1W  1M  3M  1Y\nMarket closed",
            "Weather\nSan Francisco\n61°  Partly Cloudy\nH:64° L:52°\nHourly forecast\nNow  1PM  2PM  3PM\n10-day forecast",
            "App Store\nDiscover\nArcade\nCreate\nWork\nPlay\nDevelop\nCategories\nUpdates\nGet  Open  Update All",
            "Zoom Meeting\nMute  Stop Video  Participants (6)  Chat  Share Screen  Record  Reactions  Leave\nSpeaker view\nYou are muted",
            "访达\n个人收藏\n最近使用\n应用程序\n桌面\n文稿\n下载\n名称  修改日期  大小  种类\n截屏 2026-11-28.png\n项目文件夹",
            "哔哩哔哩\n首页\n动态\n热门\n播放中\n弹幕\n投币  收藏  分享\n12.3万播放  1,024弹幕\n相关推荐",
            "股票\n上证指数  3,321.45  +0.82%\n深证成指  10,812.33  -0.15%\n分时  日K  周K  月K\n已收盘",
            "设置\n通用\n显示与亮度\n墙纸\n控制中心\n电池\n隐私与安全性\n软件更新\n存储空间",
        ],
        "notification": [
            "Battery low. 10% battery remaining.",
            "Your download is complete: report-final.zip",
            "A software update is available. Install tonight?",
            "Black Friday: 50% off everything, today only!",
            "Alex liked your photo.",
            "Backup completed successfully.",
            "电量不足，剩余 10%",
            "您关注的店铺上新啦，全场 8 折",
            "下载完成：项目资料.zip",
            "张三赞了你的动态",
            "Your Uber verification code is 5521. Don't share it with anyone.",
            "您的登录验证码是 7731，请勿告诉他人",
        ],
    ]

    static let mailApps = ["com.apple.mail", "com.microsoft.Outlook", "com.readdle.smartemail-Mac", "com.readdle.SparkDesktop",
                           "it.bloop.airmail2", "com.superhuman.electron", "com.tencent.foxmail", "com.netease.mail"]
    static let chatApps = ["com.tencent.xinWeChat", "com.apple.MobileSMS", "com.tinyspeck.slackmacgap", "ru.keepcoder.Telegram",
                           "com.hnc.Discord", "net.whatsapp.WhatsApp", "desktop.WhatsApp", "com.electron.lark", "com.bytedance.lark",
                           "com.alibaba.DingTalkMac", "com.microsoft.teams2", "com.tencent.qq", "com.facebook.archon"]

    /// The bundled presets, in the order they are offered when they score alike.
    public static let all: [IntentPreset] = [
        IntentPreset(
            id: "reply-email", kind: .reply, task: [.en: "Reply to this email", .zh: "回复这封邮件"],
            origins: ["screen", "notification"], apps: mailApps,
            keywords: ["reply", "reply all", "forward", "inbox", "subject", "unsubscribe", "best regards", "kind regards", "sent from my",
                       "回复", "全部回复", "转发", "收件箱", "主题", "发件人", "收件人", "此致", "敬礼"],
            examples: [
                "Inbox\nFrom: Sarah Chen\nTo: me\nSubject: Proposal review\nHi, could you take a look at the attached proposal and let me know your thoughts by Thursday?\nBest regards,\nSarah\nReply  Reply All  Forward",
                "Re: Contract renewal\nThanks for the update. Before we sign, can you confirm whether the price includes support for the second year?\nKind regards\nReply  Forward  Archive",
                "Subject: Interview availability\nDear candidate, we would like to invite you to a second-round interview. Please reply with the times that work for you next week.\nSent from my iPhone",
                "收件箱\n发件人：王经理\n主题：关于下周的方案评审\n你好，附件是修改后的方案，麻烦看一下有没有问题，周四前回复我。\n谢谢！\n回复  全部回复  转发",
                "主题：报销单退回\n您好，您提交的报销单缺少发票原件，请补充后重新提交，或者回复邮件说明情况。\n财务部\n回复  转发",
                "Re: 合作意向\n感谢您的来信。我们对贵司的产品很感兴趣，想进一步了解报价和交付周期，方便的话请回复。\n此致 敬礼",
            ]),
        IntentPreset(
            id: "reply-message", kind: .reply, task: [.en: "Reply to this message", .zh: "回复这条消息"],
            origins: ["screen", "notification"], apps: chatApps,
            keywords: ["typing", "delivered", "read", "message", "send", "imessage", "online", "active now",
                       "发送", "消息", "已读", "未读", "输入", "撤回", "语音通话", "视频通话", "表情"],
            examples: [
                "Alex: are you still coming to the dinner tonight?\nAlex: let me know so I can book a table\nDelivered\niMessage",
                "#design-team\nMaria: Can someone review the new onboarding mockups before 3?\nMaria: link is in the thread\nMessage #design-team",
                "Hey! Did you get a chance to look at the photos I sent? What do you think?\nActive now\nType a message",
                "张伟：今晚的聚餐你还来吗？\n张伟：我好订位子\n已读\n发送",
                "项目群（12）\n李娜：明天上午的会改到下午两点了，大家看下能不能参加\n李娜：@所有人\n输入消息",
                "妈妈：周末回家吃饭吗？给你做了红烧肉\n语音通话  视频通话\n发送",
            ]),
        IntentPreset(
            id: "fill-form", kind: .other, task: [.en: "Fill in this form", .zh: "帮我填写这个表单"],
            origins: ["screen"], apps: [],
            keywords: ["required", "submit", "first name", "last name", "full name", "email address", "phone number", "date of birth",
                       "zip code", "postal code", "street address", "select an option", "please enter", "sign up", "register",
                       "必填", "提交", "姓名", "手机号", "邮箱", "身份证", "地址", "请选择", "请输入", "出生日期", "注册"],
            examples: [
                "Registration\nFirst name *\nLast name *\nEmail address *\nPhone number\nDate of birth\nSelect an option\nI agree to the terms\nSubmit",
                "Shipping information\nFull name\nStreet address\nCity\nState\nZIP code\nPhone number (required)\nContinue to payment",
                "Job application\nUpload resume\nLinkedIn profile URL\nWhy do you want to work here? *\nAre you authorized to work in the US?\nSubmit application",
                "报名表\n姓名 *\n手机号 *\n邮箱\n身份证号\n请选择所在城市\n备注\n提交",
                "个人信息登记\n请输入真实姓名\n出生日期\n联系地址\n紧急联系人电话（必填）\n下一步",
                "开具发票\n发票抬头\n纳税人识别号\n请输入邮箱地址\n开户银行及账号\n提交申请",
            ]),
        IntentPreset(
            id: "add-calendar", kind: .booking, task: [.en: "Add this to my calendar", .zh: "加入日程"],
            origins: ["screen", "notification"], apps: ["com.apple.iCal", "com.microsoft.Outlook", "us.zoom.xos", "com.tencent.meeting"],
            keywords: ["meeting", "invitation", "invited", "join zoom", "zoom.us", "meeting id", "passcode", "agenda", "rsvp", "accept",
                       "decline", "tentative", "webinar", "appointment", "reservation confirmed",
                       "会议", "邀请", "日程", "腾讯会议", "会议号", "参会", "预约", "活动时间", "地点", "报名成功"],
            examples: [
                "Invitation: Quarterly planning\nWednesday, December 3 · 2:00 – 3:30pm\nJoin Zoom Meeting\nMeeting ID: 812 3345 9910\nPasscode: 4471\nAccept  Tentative  Decline",
                "You're invited! Product launch party\nFriday Dec 12, 7 PM\nThe Loft, 220 Market Street\nRSVP by December 8",
                "Your appointment is confirmed\nDr. Patel, Family Medicine\nMonday, December 8 at 10:15 AM\nPlease arrive 15 minutes early",
                "会议邀请：项目周会\n时间：12月4日 周四 10:00-11:00\n腾讯会议号：482 119 307\n参会人：产品组全体\n接受  拒绝",
                "活动报名成功\n活动时间：12月14日 14:00\n地点：上海市徐汇区漕溪北路 88 号 3 楼\n请提前 15 分钟签到",
                "预约成功\n就诊人：本人\n就诊时间：12月9日 上午 9:30\n科室：口腔科\n请携带身份证按时就诊",
            ]),
        IntentPreset(
            id: "add-reminder", kind: .reminder, task: [.en: "Remind me about this", .zh: "提醒我这件事"],
            origins: ["screen", "notification"], apps: [],
            keywords: ["due", "deadline", "due date", "expires", "expiring", "renew", "overdue", "payment due", "don't forget",
                       "last day", "by friday", "pick up",
                       "截止", "到期", "最晚", "别忘了", "记得", "逾期", "缴费", "续费", "过期", "取件"],
            examples: [
                "Your payment of $86.40 is due on December 15\nPay now to avoid a late fee\nAutopay is off",
                "Reminder: the assignment is due Friday at 11:59 PM\nLate submissions lose 10% per day",
                "Your passport expires in 90 days\nRenew early to avoid delays before your trip",
                "您的信用卡账单 2,386.00 元将于 12 月 18 日到期，请按时还款以免产生逾期",
                "提醒：作业截止时间为本周五 23:59，逾期不再接收",
                "您的快递已到达小区驿站，取件码 6-2-3018，请于 3 天内取件",
            ]),
        IntentPreset(
            id: "save-note", kind: .other, task: [.en: "Save this to Notes", .zh: "加入备忘录"],
            origins: ["screen"], apps: [],
            keywords: ["recipe", "ingredients", "instructions", "steps", "tips", "checklist", "itinerary", "packing list", "address",
                       "wifi password", "how to",
                       "菜谱", "食材", "做法", "步骤", "清单", "攻略", "行程", "地址", "教程", "备忘", "收藏"],
            examples: [
                "Easy weeknight pasta\nIngredients\n200 g spaghetti\n2 cloves garlic\n1 can tomatoes\nInstructions\n1. Boil the pasta\n2. Fry the garlic in olive oil\n3. Add tomatoes and simmer",
                "Tokyo itinerary\nDay 1: Asakusa, Senso-ji, Skytree\nDay 2: Shibuya, Harajuku, Meiji Shrine\nDay 3: Day trip to Kamakura\nTips: get a Suica card at the airport",
                "Packing list for camping\nTent\nSleeping bag\nHeadlamp\nWater filter\nFirst aid kit\nRain jacket",
                "红烧肉的做法\n食材：五花肉 500 克、冰糖 30 克、生抽、老抽、料酒\n步骤：1. 五花肉切块焯水 2. 小火炒糖色 3. 加水炖一小时",
                "成都三日游攻略\n第一天：宽窄巷子、人民公园喝茶\n第二天：大熊猫基地、春熙路\n第三天：都江堰\n交通：地铁很方便",
                "装修清单\n1. 量好客厅尺寸\n2. 选瓷砖颜色\n3. 预约水电师傅\n4. 买窗帘",
            ]),
        IntentPreset(
            id: "summarize", kind: .research, task: [.en: "Summarize this", .zh: "总结一下"],
            origins: ["screen"], apps: [],
            keywords: ["min read", "abstract", "introduction", "conclusion", "published", "share this article", "references",
                       "in this paper", "executive summary",
                       "阅读", "摘要", "引言", "结论", "发布于", "作者", "全文", "原文", "参考文献"],
            examples: [
                "8 min read\nThe central bank kept interest rates unchanged on Wednesday, citing slowing inflation but a still tight labor market. Analysts expect the first cut early next year, though several officials warned that",
                "Abstract\nWe present a method for training retrieval models with weak supervision from user interactions. Our approach outperforms strong baselines on three benchmarks while requiring no labeled data. In this paper, we",
                "Executive summary\nRevenue grew 14% year over year, driven by subscriptions. Operating costs rose faster than expected because of hiring in sales and support. The board recommends",
                "发布于 2026-11-20 · 阅读 3.2 万\n近日，多地出台新政策支持新能源汽车消费，包括购车补贴、充电设施建设等。业内人士认为，这将进一步推动市场增长，但也有专家指出",
                "摘要：本文提出了一种基于用户行为的检索排序方法，在三个公开数据集上取得了优于基线的效果，并且无需人工标注。引言：近年来",
                "原文链接\n作者：李明\n这篇文章讨论了远程办公对团队协作的影响。作者认为，异步沟通虽然提高了专注度，但也带来了信息分散的问题，因此建议",
            ]),
    ]
}
