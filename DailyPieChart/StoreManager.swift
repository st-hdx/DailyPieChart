import StoreKit

// MARK: - Review prompt

/// レビュー依頼を出す場面の管理。OS 側でも年3回までに制限されるが、
/// 「いつ声をかけるか」はこちらで選ぶ必要がある。
/// 作成作業の途中で割り込まないよう、数回使ってからにしている。
enum ReviewPrompt {
    private static let launchCountKey = "reviewLaunchCount"
    private static let promptedVersionKey = "reviewPromptedVersion"
    private static let minimumLaunches = 3

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    static func registerLaunch() {
        let count = UserDefaults.standard.integer(forKey: launchCountKey)
        UserDefaults.standard.set(count + 1, forKey: launchCountKey)
    }

    /// テスト中は出さない。UIテストではダイアログが画面を覆って以降の操作が届かなくなる。
    /// **完全一致で書かないこと。** 引数の綴りはアプリごとに違い
    /// (-uiTestReset / -uitestReset / -uiTestSeed…)、1文字違うと黙って無効になる。
    private static var isTesting: Bool {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return true }
        return ProcessInfo.processInfo.arguments.contains { $0.lowercased().hasPrefix("-uitest") }
    }

    /// 一日が24時間ちょうどで完成した＝成功体験の直後だけ声をかける。
    static var shouldAsk: Bool {
        !isTesting
            && UserDefaults.standard.integer(forKey: launchCountKey) >= minimumLaunches
            && UserDefaults.standard.string(forKey: promptedVersionKey) != currentVersion
    }

    static func markAsked() {
        UserDefaults.standard.set(currentVersion, forKey: promptedVersionKey)
    }
}

// MARK: - Purchases

@MainActor
class StoreManager: ObservableObject {
    static let proProductID = "com.dailypiechart.pro"

    // 無料枠が3人だと一覧の半分がロックで埋まり、体験する前に出し渋りの印象が出る。
    // 課金理由は偉人の追加ではなく複数スケジュールと共有カードのテーマ側に置く。
    static let freePersonLimit    = 5
    // スケジュールが1件だけだと、2件目を作ろうとした瞬間に壁が出る。
    // このアプリの価値は「平日と週末を切り替えて持てる」ことなので、
    // それを体験する前に課金を求める形になっていた。計測でも、実ユーザー2人が
    // 日をまたいで無料枠に当たり続けながら購入ボタンに一度も触れていない。
    // 2件持てれば切り替えが成立し、3件目の壁では価値を知った状態になる。
    static let freeScheduleLimit  = 2

    @Published var isPro: Bool = false
    @Published var proProduct: Product? = nil
    @Published var isLoading: Bool = false
    @Published var errorMessage: String? = nil

    private var transactionListener: Task<Void, Never>?

    init() {
        transactionListener = listenForTransactions()
        Task {
            await loadProducts()
            await refreshPurchaseStatus()
        }
    }

    deinit {
        transactionListener?.cancel()
    }

    // MARK: - Load

    func loadProducts() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let fetched = try await Product.products(for: [Self.proProductID])
            proProduct = fetched.first
            if proProduct == nil {
                // 取得は成功したのに商品が無い＝ASC側でIAPが未承認か、製品IDの不一致。
                // 購入ボタンが一度も描かれないので、計測しないと「押されていない」と誤読する。
                errorMessage = L("error.product_not_found")
                Analytics.shared.track(AnalyticsEvent.paywallProductMissing, ["reason": "empty"])
            }
        } catch {
            errorMessage = L("error.product_load_failed")
            Analytics.shared.track(AnalyticsEvent.paywallProductMissing, ["reason": "error"])
        }
    }

    // MARK: - Purchase

    func purchase() async {
        guard let product = proProduct else { return }
        Analytics.shared.track(AnalyticsEvent.paywallTapped)
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        let startedAt = Date()

        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                let tx = try checkVerified(verification)
                await refreshPurchaseStatus()
                await tx.finish()
                Analytics.shared.track(AnalyticsEvent.purchaseSucceeded)
            case .userCancelled, .pending:
                // やめたと失敗は分けて数える。一緒にすると、値段の問題なのか
                // 迷いなのか、あとから区別できない。
                // 速すぎるキャンセルは件数を分けて数える。表示だけ出していたので、
                // 端末制限で弾かれた人が何人いるのかが後から分からなかった。
                let blocked = Date().timeIntervalSince(startedAt) < 1.0
                // 2026-12-16追記: blocked=true の正体はAppleの審査担当。端末制限でもバグでもない。
                // can_pay を送れた9台を棚卸ししたところ、全台が language=en・1日だけ・3〜6分・
                // 直前に提出したビルド番号で、12-07 15:33〜15:38に栞→DailyPieChart→ライフマップ、
                // 12-13 03:53〜03:57に痛みログ→ArtMuse と数分で横断していた。審査環境では購入が
                // 即座に userCancelled で返る。**失った売上は無い。**
                // 実ユーザーの判別は blocked=false のほう。storefront を足したのは、審査担当か
                // 実ユーザーかをもう一段はっきり仕分けるため。
                let elapsedMS = Int(Date().timeIntervalSince(startedAt) * 1000)
                let osVersion = ProcessInfo.processInfo.operatingSystemVersion
                let storefront = await Storefront.current?.countryCode ?? "unknown"
                Analytics.shared.track(AnalyticsEvent.purchaseCancelled,
                                       ["blocked": blocked ? "true" : "false",
                                        "can_pay": AppStore.canMakePayments ? "true" : "false",
                                        "elapsed_ms": String(elapsedMS),
                                        "ios": "\(osVersion.majorVersion).\(osVersion.minorVersion)",
                                        "storefront": storefront])
                // タップから1秒未満での即時キャンセルは、人間が確認シートを見て
                // 判断した結果ではありえない(Face ID確認は数秒かかる)。実機検証で
                // 購入自体は正常に成立することを確認済みなので、スクリーンタイム等の
                // 端末側制限で確認シートが一度も出ないまま弾かれているケースと判断する。
                if blocked {
                    errorMessage = L("error.purchase_blocked_by_restriction")
                }
            @unknown default:
                break
            }
        } catch {
            Analytics.shared.track(AnalyticsEvent.purchaseFailed)
            errorMessage = L("error.purchase_failed")
        }
    }

    func restorePurchases() async {
        Analytics.shared.track(AnalyticsEvent.restoreTapped)
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            try await AppStore.sync()
            await refreshPurchaseStatus()
        } catch {
            errorMessage = L("error.restore_failed")
        }
    }

    // MARK: - Status

    func refreshPurchaseStatus() async {
        var hasPro = false
        for await result in Transaction.currentEntitlements {
            if case .verified(let tx) = result,
               tx.productID == Self.proProductID,
               tx.revocationDate == nil {
                hasPro = true
            }
        }
        isPro = hasPro
    }

    // MARK: - Helpers

    private func checkVerified<T>(_ result: VerificationResult<T>) throws -> T {
        switch result {
        case .unverified(_, let error): throw error
        case .verified(let value): return value
        }
    }

    private func listenForTransactions() -> Task<Void, Never> {
        Task {
            for await result in Transaction.updates {
                if case .verified(let tx) = result {
                    await refreshPurchaseStatus()
                    await tx.finish()
                }
            }
        }
    }
}
