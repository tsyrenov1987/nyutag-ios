// Нютаг. Состояние приложения для экранов: вошли или нет, список чатов, выход. Под капотом хранитель входа,
// синхронизация и крипто-машина; экраны видят только `phase` и `lines`.

import Foundation
import NyutagCore
import Observation
import UIKit
import UserNotifications

@MainActor @Observable
final class AppSession {
    enum Phase: Equatable { case launching, signedOut, signedIn }

    /// Одна на процесс: VoIP-пуш может поднять вход раньше, чем появится экран.
    static let shared = AppSession()

    enum SignInFailure: Error, Equatable { case wrongPassword, tooOften, noNetwork, broken }

    enum DeviceCheckFailure: Error, Equatable { case noOtherDevice, noNetwork }

    private(set) var phase: Phase = .launching
    private(set) var lines: [ChatLine] = []
    /// Блокированные (`m.ignored_user_list`): их реплики не показываем, сервер их события не присылает.
    private(set) var ignored: Set<String> = []
    /// Версия правил (EULA): поднимаем, когда условия меняются, и экран согласия покажется снова.
    static let rulesVersion = 1
    /// Учётка на этом телефоне приняла правила; до этого вместо главного экрана — экран правил.
    private(set) var rulesAccepted = false
    static let filterKey = "nyutag.filterWords"
    /// Закрывать мат и оскорбления в чужих репликах и в списке чатов. По умолчанию включено.
    var filterWords = UserDefaults.standard.object(forKey: AppSession.filterKey) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(filterWords, forKey: Self.filterKey)
            revision += 1
            Task { await refresh() }
        }
    }
    /// Чаты без звука: правила уведомлений комнат из `m.push_rules`.
    private(set) var muted: Set<String> = []
    /// Число на значке приложения, которое поставили сами.
    @ObservationIgnored private var badge: Int?
    /// Сообщества (`m.space`), где мы участники: в список чатов не попадают, живут на своей вкладке.
    private(set) var communities: [ChatLine] = []
    /// Закреплённые чаты и папки.
    private(set) var layout = ChatLayout()
    /// Код из открытой ссылки-приглашения: экран входа откроет с ним регистрацию.
    var pendingInvite: String?
    /// Итог привязки кода по ссылке-приглашению у вошедшего: текст для окна.
    var inviteClaimNote: String?
    /// Вкладка, которую просит открыть ссылка (nyutag://calendar из виджета).
    var requestedTab: Int?
    /// Открыть сообщество по ссылке, когда вкладка «Сообщества» появится.
    var pendingCommunity: String?
    /// Комната «Избранного», если уже заведена.
    private(set) var savedRoom: String?
    private(set) var me: String?
    /// Свой аватар (`mxc://…`) из профиля; меняется после загрузки нового.
    private(set) var myAvatarURL: String?
    /// Чем кончилась попытка открыть историю паролем.
    private(set) var history: PasswordUnlockOutcome?
    /// Растёт на каждой синхронизации: открытый чат по нему перечитывает ленту из базы.
    private(set) var revision = 0
    /// Кто сейчас набирает текст: комната → собеседники, кроме нас.
    private(set) var typing: [String: [String]] = [:]
    /// Кто в сети, по пользователю — из `m.presence` синхронизации.
    private(set) var presence: [String: Relations.Presence] = [:]
    /// Проверка своего устройства по эмодзи: этот вход просит подтверждения или подтверждает новый вход.
    private(set) var deviceCheck: VerificationFlow?
    /// Имя другого устройства из списка устройств учётки.
    private(set) var deviceCheckName: String?
    /// Вход подтверждён, ключи переписки ещё идут с другого устройства.
    private(set) var awaitingKeys = false
    /// Окно проверки открыто: его поднимает пришедший запрос или карточка «подтвердите вход».
    var showDeviceCheck = false
    /// Отложенные сообщения всех учёток телефона; отправляем только свои.
    private(set) var scheduled = ScheduledQueue(data: UserDefaults.standard.data(forKey: AppSession.scheduledKey))
    /// Звонки: экран звонка смотрит сюда.
    @ObservationIgnored let calls = CallDesk()

    @ObservationIgnored private let keeper: AccountKeeper?
    @ObservationIgnored private var account: SignedInAccount?
    @ObservationIgnored private var engine: SyncEngine?
    @ObservationIgnored private var machine: CryptoMachine?
    @ObservationIgnored private var pump: Task<Void, Never>?
    @ObservationIgnored private let opened = OpenedCache()
    /// Свежие события, которые пока нечем расшифровать: в них может быть сигнал звонка.
    @ObservationIgnored private var lockedSignals: [(event: Event, roomID: String)] = []
    /// Скачанные вложения. Зашифрованные лежат на диске шифртекстом, открытым текстом — только в памяти.
    @ObservationIgnored private var media: MediaCache?
    /// Проверки, которые человек закрыл или которые мы уже начали: второй раз не поднимаем и не начинаем.
    @ObservationIgnored private var closedChecks: Set<String> = []
    @ObservationIgnored private var startedChecks: Set<String> = []
    @ObservationIgnored private var adoptedChecks: Set<String> = []
    /// Сколько записей раскладки ещё в пути: пока они идут, в базе старая версия, её не подхватываем.
    @ObservationIgnored private var layoutWrites = 0
    @ObservationIgnored private var scheduler: Task<Void, Never>?
    @ObservationIgnored private var sendingScheduled: Set<String> = []
    /// Приглашения, которые уже пробовали принять: отказ сервера не повторяем на каждом /sync.
    @ObservationIgnored private var autoJoined: Set<String> = []

    init(keeper: AccountKeeper? = .app()) {
        self.keeper = keeper
    }

    /// Запуск: сохранённый вход поднимаем без сети, список строится из базы сразу.
    func launch() async {
        guard phase == .launching else { return }
        guard let keeper, let account = try? keeper.restore() else {
            phase = .signedOut
            return
        }
        await start(account, password: nil)
    }

    /// Приложение проснулось (VoIP-пуш, возврат на экран): синхронизация не должна досыпать паузу или висеть
    /// на соединении, умершем во сне, — входящему звонку нужен offer прямо сейчас. Дверь проверяем следом:
    /// если её сменят, будим ещё раз.
    func wakeSync() async {
        // Пока спали, значок мог переставить пуш.
        badge = nil
        setBadge()
        await engine?.wake()
        await DoorHub.shared.appBecameActive()
        await engine?.wake()
        await dropForgotten()
    }

    /// Вход по имени, телефону или почте. Телефон и почту сервер Нютага переводит в Matrix ID.
    /// `displayName` — имя нового участника сразу после регистрации: ставим его в профиль до первого /sync.
    func signIn(identifier: String, password: String, displayName: String? = nil) async throws(SignInFailure) {
        guard let keeper else { throw .broken }
        let typed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard await DoorHub.shared.waitUntilUp() else { throw .noNetwork }
        do {
            var user = typed
            if Self.needsResolve(typed) {
                user = try await NyutagService(client: DoorHub.shared.makeClient()).resolve(identifier: typed, password: password)
            }
            let account = try await keeper.signIn(homeserver: DoorHub.coreURL, user: user, password: password,
                                                  deviceName: "Нютаг iPhone")
            if let displayName {
                try? await account.client.setDisplayName(userID: account.session.userID, displayName)
                // Новый участник принял правила галочкой в форме регистрации.
                Self.rememberRules(account.session.userID)
            }
            await start(account, password: password)
        } catch let error as MatrixError {
            #if DEBUG
            print("ui-check: отказ входа: \(error)")
            #endif
            throw Self.failure(error)
        } catch {
            #if DEBUG
            print("ui-check: отказ входа: \(error)")
            #endif
            throw .broken
        }
    }

    func signOut() async {
        guard let account, let keeper else { return }
        await stop()
        if let token = PushDoor.shared.currentToken {
            try? await account.client.removeApplePush(token: token, environment: PushDoor.environment)
        }
        if let token = CallRinger.shared.voipToken {
            try? await account.client.removeVoipPush(token: token, environment: PushDoor.environment)
        }
        try? await keeper.signOut(account)
        await forgetLocally(account)
    }

    /// Удалить аккаунт на сервере навсегда (App Store 5.1.1(v)) и стереть всё местное. Сервер просит пароль.
    func deleteAccount(password: String) async throws(SignInFailure) {
        guard let account, let keeper else { throw .broken }
        guard await DoorHub.shared.waitUntilUp() else { throw .noNetwork }
        do {
            try await account.client.deactivate(userID: account.session.userID, password: password)
        } catch {
            #if DEBUG
            print("ui-check: отказ удаления аккаунта: \(error)")
            #endif
            throw Self.failure(error)
        }
        await stop()
        try? keeper.forget(userID: account.session.userID)
        await forgetLocally(account)
    }

    /// Где открыт аккаунт: своё устройство первым.
    func devices() async throws(SignInFailure) -> [AccountDevice] {
        guard let account else { throw .broken }
        guard await DoorHub.shared.waitUntilUp() else { throw .noNetwork }
        do {
            return AccountDevice.sorted(try await account.client.devices(), current: account.session.deviceID)
        } catch {
            throw Self.failure(error)
        }
    }

    var deviceID: String? { account?.session.deviceID }

    func renameDevice(_ deviceID: String, to name: String) async throws(SignInFailure) {
        guard let account else { throw .broken }
        do {
            try await account.client.renameDevice(deviceID, to: name)
        } catch {
            throw Self.failure(error)
        }
    }

    /// Выйти на другом устройстве. Своё сюда не попадает: для него обычный выход.
    func signOutDevice(_ deviceID: String, password: String) async throws(SignInFailure) {
        guard let account, deviceID != account.session.deviceID else { throw .broken }
        guard await DoorHub.shared.waitUntilUp() else { throw .noNetwork }
        do {
            try await account.client.deleteDevice(deviceID, userID: account.session.userID, password: password)
        } catch {
            #if DEBUG
            print("ui-check: отказ выхода на устройстве: \(error)")
            #endif
            throw Self.failure(error)
        }
    }

    /// Общий хвост выхода и удаления: стираем всё, что знали об учётке, и уходим на экран входа.
    private func forgetLocally(_ account: SignedInAccount) async {
        Self.forgetLockedHistory(account.session.userID)
        try? await media?.clear()
        media = nil
        historyNeedsSignIn = false
        self.account = nil
        myAvatarURL = nil
        lines = []
        ignored = []
        muted = []
        setBadge()
        layout = ChatLayout()
        savedRoom = nil
        autoJoined = []
        setScheduled(scheduled.removingAccount(account.session.userID))
        typing = [:]
        presence = [:]
        me = nil
        history = nil
        deviceCheck = nil
        deviceCheckName = nil
        awaitingKeys = false
        showDeviceCheck = false
        rulesAccepted = false
        phase = .signedOut
    }

    // MARK: Правила

    private static func rulesKey(_ userID: String) -> String { "nyutag.rules.\(userID)" }

    private static func rememberRules(_ userID: String) {
        UserDefaults.standard.set(rulesVersion, forKey: rulesKey(userID))
    }

    /// Согласие с правилами: на телефоне и в данных учётки на сервере, чтобы оно было записано и у нас.
    func acceptRules() {
        guard let account, let me else { return }
        Self.rememberRules(me)
        rulesAccepted = true
        let content: JSONValue = ["version": .int(Self.rulesVersion), "accepted_ts": .int(Int(Date().timeIntervalSince1970 * 1000))]
        let client = account.client
        Task { try? await client.setAccountData(userID: me, type: "chat.nyutag.rules", content: content) }
    }

    // MARK: Старая история

    /// Установка до 24.10 запомнила «старые сообщения закрыты ключом»: пароля в памяти нет, открыть историю может
    /// только новый вход паролем (ключ восстановления больше не спрашиваем).
    private(set) var historyNeedsSignIn = false

    /// Флаг без секретов от прежних версий; новые его только снимают.
    private static func forgetLockedHistory(_ userID: String) {
        UserDefaults.standard.removeObject(forKey: "nyutag.historyLocked.\(userID)")
    }

    private static func rememberedHistory(for userID: String) -> Bool {
        UserDefaults.standard.object(forKey: "nyutag.historyLocked.\(userID)") != nil
    }

    // MARK: Подтверждение с другого устройства

    /// Попросить подтверждение у своих других устройств: там появится запрос, потом те же эмодзи.
    func askOtherDevice() async throws(DeviceCheckFailure) {
        guard let machine, let me else { throw .noNetwork }
        do {
            let id = try await machine.requestVerification(userID: me)
            deviceCheck = await machine.verification(id)
            deviceCheckName = nil
        } catch .badPayload {
            throw .noOtherDevice
        } catch {
            throw .noNetwork
        }
    }

    /// «Это я»: согласиться на запрос нового входа.
    func acceptDeviceCheck() async {
        guard let machine, let id = deviceCheck?.transactionID else { return }
        // Свои задачи: экран может закрыться или перерисоваться посреди обмена, а недосланный шаг повесит проверку.
        try? await Task { try await machine.acceptVerification(id) }.value
        await followDeviceCheck()
    }

    func confirmEmoji() async {
        guard let machine, let id = deviceCheck?.transactionID else { return }
        do {
            try await Task { try await machine.confirmSas(id) }.value
        } catch {
            #if DEBUG
            print("ui-check: сверка не закончена: \(error)")
            #endif
        }
        await followDeviceCheck()
    }

    /// Эмодзи разные или «это не я»: проверка отменяется у обеих сторон.
    func rejectDeviceCheck(mismatch: Bool) async {
        guard let machine, let id = deviceCheck?.transactionID else { return }
        await Task {
            await machine.cancelVerification(id, code: mismatch ? "m.mismatched_sas" : "m.user",
                                             reason: mismatch ? "Эмодзи не совпали" : "Отменено пользователем")
        }.value
        await followDeviceCheck()
    }

    /// Окно закрыто: незаконченная проверка отменяется.
    func closeDeviceCheck() async {
        showDeviceCheck = false
        guard let flow = deviceCheck else { return }
        closedChecks.insert(flow.transactionID)
        switch flow.state {
        case .done, .cancelled: break
        default: await machine?.cancelVerification(flow.transactionID)
        }
        deviceCheck = nil
        deviceCheckName = nil
    }

    /// После каждой синхронизации и каждого действия: новое состояние проверки, пришедший запрос, ключи.
    private func followDeviceCheck() async {
        guard let machine, let me else { return }
        if let current = deviceCheck {
            if let fresh = await machine.verification(current.transactionID), fresh != current { deviceCheck = fresh }
        } else if let incoming = await machine.verificationFlows.first(where: {
            $0.incoming && $0.otherUserID == me && $0.roomID == nil && $0.state == .requested
                && !closedChecks.contains($0.transactionID)
        }) {
            deviceCheck = incoming
            showDeviceCheck = true
        }
        guard let flow = deviceCheck else { return }
        if deviceCheckName == nil, let other = flow.otherDeviceID {
            let device = try? await machine.devices(for: [me]).first { $0.deviceID == other }
            deviceCheckName = device?.displayName.flatMap { $0.isEmpty ? nil : $0 }
        }
        if flow.state == .ready, startedChecks.insert(flow.transactionID).inserted {
            Task { await startEmoji(flow.transactionID, afterPause: flow.incoming) }
        }
        if flow.state == .done, historyNeedsSignIn,
           adoptedChecks.insert(flow.transactionID).inserted {
            awaitingKeys = true
            Task { await adoptKeysFromOtherDevice() }
        }
    }

    /// Начинает тот, кто просил; на чужой запрос сначала ждём начала оттуда и только потом начинаем сами.
    private func startEmoji(_ id: String, afterPause: Bool) async {
        guard let machine else { return }
        if afterPause { try? await Task.sleep(for: .seconds(3)) }
        if await machine.verification(id)?.state == .ready { try? await machine.startSas(id) }
        if deviceCheck?.transactionID == id, let fresh = await machine.verification(id) { deviceCheck = fresh }
    }

    /// Ключи кросс-подписи и бэкапа идут с проверенного устройства отдельными сообщениями. Ждём их до 30 секунд.
    /// Хранилища на сервере не было — заводим его под паролем этого входа, и следующим входам хватит пароля.
    private func adoptKeysFromOtherDevice() async {
        guard let machine, let me else { return }
        for _ in 0..<30 {
            if await machine.hasCrossSigningKeys, await machine.hasBackupKey { break }
            try? await Task.sleep(for: .seconds(1))
        }
        guard await machine.hasCrossSigningKeys else {
            awaitingKeys = false
            return
        }
        history = .opened(imported: 0)
        #if DEBUG
        print("ui-check: ключи с другого устройства пришли, история: \(history.map { "\($0)" } ?? "?")")
        #endif
        awaitingKeys = false
        historyNeedsSignIn = false
        Self.forgetLockedHistory(me)
        await refresh()
        revision += 1
    }

    // MARK: Открытый чат

    func feed(_ roomID: String, limit: Int) async -> [FeedItem] {
        guard let account, let me else { return [] }
        let items = (try? await ChatFeed.items(roomID: roomID, store: account.store, me: me, limit: limit, ignored: ignored,
                                               decrypt: opener())) ?? []
        let hidden = Self.reported(by: me)
        let filter = filterWords
        return items.compactMap { item in
            if hidden.contains(item.id) { return nil }
            guard filter, !item.isMine else { return item }
            return item.filtered() ?? item
        }
    }

    /// Кто прочитал свою реплику в группе.
    func readers(of item: FeedItem, in roomID: String) async -> (read: [String], unread: [String]) {
        guard let account, let me else { return ([], []) }
        return (try? await ChatFeed.readers(roomID: roomID, ts: item.ts, store: account.store, me: me)) ?? ([], [])
    }

    // MARK: Блокировка и жалоба

    func isBlocked(_ userID: String) -> Bool { ignored.contains(userID) }

    /// Заблокировать или разблокировать: список уходит на сервер и в базу, лента и список чатов перестраиваются.
    func setBlocked(_ userID: String, _ blocked: Bool) async -> Bool {
        guard let account, let me else { return false }
        var users = ignored
        if blocked { users.insert(userID) } else { users.remove(userID) }
        guard users != ignored else { return true }
        do {
            try await account.client.setIgnoredUsers(users, userID: me, store: account.store)
        } catch {
            #if DEBUG
            print("ui-check: блокировка не записалась: \(error)")
            #endif
            return false
        }
        ignored = users
        await refresh()
        revision += 1
        // Блокировка — сигнал модератору: сервер пересылает жалобу на человека разработчику.
        if blocked {
            let client = account.client
            Task { try? await client.reportUser(userID, reason: "Blocked by \(me)") }
        }
        return true
    }

    /// Жалоба модератору на сообщение. Сообщение сразу пропадает из ленты у того, кто пожаловался.
    func report(_ eventID: String, in roomID: String, reason: String) async -> Bool {
        guard let account, let me else { return false }
        guard (try? await account.client.report(roomID: roomID, eventID: eventID, reason: reason)) != nil else { return false }
        var hidden = Self.reported(by: me)
        hidden.insert(eventID)
        UserDefaults.standard.set(Array(hidden), forKey: Self.reportedKey(me))
        revision += 1
        return true
    }

    /// Жалоба модератору на человека или на группу целиком (`roomID`).
    func report(user userID: String? = nil, room roomID: String? = nil, reason: String) async -> Bool {
        guard let account else { return false }
        if let userID {
            return (try? await account.client.reportUser(userID, reason: reason)) != nil
        }
        guard let roomID else { return false }
        return (try? await account.client.reportRoom(roomID, reason: reason)) != nil
    }

    private static func reportedKey(_ me: String) -> String { "nyutag.reported.\(me)" }

    /// Реплики, на которые пожаловались с этого телефона: в ленте их больше не показываем.
    private static func reported(by me: String) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: reportedKey(me)) ?? [])
    }

    /// Докачать историю назад. `false` — дальше начало чата (или нет сети).
    func older(_ roomID: String) async -> Bool {
        guard let engine else { return false }
        let page = try? await engine.backfill(roomID: roomID)
        return page?.hasMore ?? false
    }

    /// Отправка текста, в шифрованный чат — через машину. Тот же `transactionID` при повторе сервер не дублирует.
    func send(_ text: String, to roomID: String, replyTo: String?, transactionID: String) async -> String? {
        var content: [String: JSONValue] = ["msgtype": "m.text", "body": .string(text)]
        if let replyTo { content["m.relates_to"] = ["m.in_reply_to": ["event_id": .string(replyTo)]] }
        return await post(EventType.message, .object(content), to: roomID, transactionID: transactionID)
    }

    /// Переслать реплику в другой чат. Берём её из базы (расшифровав), правленый текст — как его видно в ленте.
    func forward(_ item: FeedItem, from roomID: String, to target: String) async -> String? {
        guard let account, let stored = try? await account.store.event(item.id) else { return nil }
        let event = stored.type == EventType.encrypted ? await opener()(stored, roomID) : stored
        guard let event else { return nil }
        var replaced: JSONValue?
        if item.edited, case .text(let text) = item.body { replaced = ["msgtype": "m.text", "body": .string(text)] }
        guard let out = Forwarding.content(of: event, replaced: replaced) else { return nil }
        return await post(out.type, out.content, to: target)
    }

    /// Новый текст своей реплики.
    func edit(_ eventID: String, text: String, in roomID: String) async -> Bool {
        await post(EventType.message, Relations.edit(of: eventID, text: text), to: roomID) != nil
    }

    /// Удалить реплику у всех.
    func delete(_ eventID: String, in roomID: String) async -> Bool {
        (try? await account?.client.redact(roomID: roomID, eventID: eventID)) != nil
    }

    /// Таймер автоудаления чата, как его видит база после последнего /sync.
    func autoDelete(_ roomID: String) async -> AutoDelete {
        guard let account else { return AutoDelete() }
        return (try? await AutoDelete.load(roomID: roomID, store: account.store)) ?? AutoDelete()
    }

    /// Новый таймер с этого момента; `nil` — сервер не принял (например, не хватает прав в группе).
    func setAutoDelete(_ ttl: Int, in roomID: String) async -> AutoDelete? {
        guard let account else { return nil }
        let rule = AutoDelete.starting(ttl)
        do {
            _ = try await account.client.setState(roomID: roomID, type: EventType.autodelete, content: rule.json)
            return rule
        } catch {
            #if DEBUG
            print("ui-check: таймер не записан: \(error)")
            #endif
            return nil
        }
    }

    /// Реакция: нашей с таким ключом ещё нет — ставим, есть — снимаем.
    func toggleReaction(_ key: String, on item: FeedItem, in roomID: String) async -> Bool {
        if let mine = item.reactions.first(where: { $0.key == key })?.myEventID { return await delete(mine, in: roomID) }
        return await post(EventType.reaction, Relations.reaction(to: item.id, key: key), to: roomID) != nil
    }

    /// Событие в комнату; в шифрованную — через машину.
    private func post(_ type: String, _ content: JSONValue, to roomID: String,
                      transactionID: String = TransactionID.make()) async -> String? {
        guard let account else { return nil }
        let encrypted = (try? await account.store.room(roomID))?.isEncrypted ?? false
        do {
            if encrypted {
                guard let machine else { return nil }
                return try await machine.sendEncrypted(roomID: roomID, type: type, content: content, transactionID: transactionID)
            }
            return try await account.client.send(roomID: roomID, type: type, content: content, transactionID: transactionID)
        } catch {
            #if DEBUG
            print("ui-check: отправка \(type) не прошла: \(error)")
            #endif
            var server = error as? MatrixError
            if case .server(let inner)? = error as? E2EEError { server = inner }
            if server?.errcode == "M_FORBIDDEN" { Task { await dropForgotten() } }
            return nil
        }
    }

    /// Файл или картинка в чат: в шифрованный — шифртекстом (ключ уедет внутри реплики), в открытый — как есть.
    func sendAttachment(_ file: OutgoingFile, to roomID: String, transactionID: String) async -> String? {
        guard let account else { return nil }
        let encrypted = (try? await account.store.room(roomID))?.isEncrypted ?? false
        let source: Attachment.Source
        do {
            if encrypted {
                source = .sealed(try await account.client.uploadEncrypted(file.data, contentType: file.mimetype))
            } else {
                source = .plain(try await account.client.uploadMedia(file.data, contentType: file.mimetype, filename: file.name))
            }
        } catch {
            #if DEBUG
            print("ui-check: загрузка вложения не прошла: \(error)")
            #endif
            return nil
        }
        var preview: Attachment.Preview?
        if let thumb = file.thumbnail {
            // Миниатюра ролика — тем же способом, что и сам файл. Без неё ролик всё равно уйдёт.
            let thumbSource: Attachment.Source? = if encrypted {
                (try? await account.client.uploadEncrypted(thumb, contentType: "image/jpeg")).map(Attachment.Source.sealed)
            } else {
                (try? await account.client.uploadMedia(thumb, contentType: "image/jpeg", filename: "thumb.jpg")).map(Attachment.Source.plain)
            }
            if let thumbSource {
                let pixels = ImageMemory.pixelSize(thumb)
                preview = Attachment.Preview(source: thumbSource, size: thumb.count, width: pixels?.width, height: pixels?.height)
            }
        }
        let content = Attachment.content(source, name: file.name, mimetype: file.mimetype, size: file.data.count,
                                         width: file.width, height: file.height, viewOnce: file.viewOnce,
                                         preview: preview, duration: file.duration, voice: file.voice)
        return await post(EventType.message, content, to: roomID, transactionID: transactionID)
    }

    /// Содержимое вложения, уже расшифрованное. `preview` — миниатюра для ленты, если она есть.
    func attachmentData(_ attachment: Attachment, preview: Bool) async -> Data? {
        guard let media else { return nil }
        switch preview ? (attachment.thumbnail ?? attachment.source) : attachment.source {
        case .sealed(let file):
            return try? await media.decrypted(file)
        case .plain(let mxc):
            // Открытую картинку без своей миниатюры уменьшит сервер.
            let size = preview && attachment.thumbnail == nil ? (width: 800, height: 800) : nil
            return try? await media.data(mxc, size: size)
        }
    }

    // MARK: Поиск по сообщениям

    @ObservationIgnored private var indexing = false
    @ObservationIgnored private var indexedCount = -1
    /// Реплика, к которой надо прокрутить чат после открытия из поиска.
    var jump: (roomID: String, eventID: String)?

    /// Совпадения по тексту во всех чатах (только в тех, что есть в списке), новые первыми.
    func search(_ query: String, in roomID: String? = nil) async -> [SearchHit] {
        guard let account else { return [] }
        let known = Set(lines.map(\.id))
        let hits = (try? await Search.find(query, in: roomID, store: account.store, limit: 80)) ?? []
        return hits.filter { known.contains($0.roomID) }
    }

    /// Фоновый проход индекса: только когда в базе прибавились события и предыдущий проход закончен.
    private func indexSearch() async {
        guard let account, !indexing else { return }
        let count = (try? await account.store.eventCount()) ?? 0
        guard count != indexedCount else { return }
        indexing = true
        defer { indexing = false }
        let added = (try? await Search.index(store: account.store, decrypt: opener())) ?? 0
        indexedCount = count
        #if DEBUG
        if added > 0 { print("ui-check: поиск: в индекс легло \(added)") }
        #endif
    }

    // MARK: Новости Нютага

    /// Обращения разработчика с сервера (`announce.json`), свежие сверху. Показываются каналом «Новости Нютага».
    private(set) var news: [Announcement] = []
    static let newsSeenKey = "nyutag.newsSeen"

    /// Сколько объявлений ещё не открывали.
    var unreadNews: Int {
        let seen = Set(UserDefaults.standard.stringArray(forKey: Self.newsSeenKey) ?? [])
        return news.filter { !seen.contains($0.id) }.count
    }

    func markNewsSeen() {
        guard unreadNews > 0 else { return }
        UserDefaults.standard.set(news.map(\.id), forKey: Self.newsSeenKey)
        revision += 1
    }

    private func loadNews() async {
        guard let account else { return }
        #if DEBUG
        if ProcessInfo.processInfo.environment["NYUTAG_UI_NEWS_FAKE"] != nil {
            news = [Announcement(id: "demo-2026-10", from: .now, title: .init(["ru": "Нютаг 2.0 уже в App Store", "bxr": "Нютаг 2.0 App Store-то бии", "en": "Nyutag 2.0 is in the App Store"]),
                                 body: .init(["ru": "Новое приложение написано с нуля: свой движок, звонки, стикеры, папки и исчезающие сообщения. Спасибо, что остаётесь с нами.", "en": "The new app is written from scratch: own engine, calls, stickers, folders and disappearing messages. Thank you for staying with us."]),
                                 actions: [.init(kind: .url(URL(string: "https://nyutag.chat/")!), label: .init(["ru": "Подробнее", "bxr": "Дэлгэрэнгы", "en": "Learn more"])),
                                           .init(kind: .donate, label: .init(["ru": "Поддержать Нютаг", "bxr": "Нютагта туһалха", "en": "Support Nyutag"]))])]
            print("ui-check: новости: подставлена пробная, непрочитанных \(unreadNews)")
            return
        }
        #endif
        guard let fresh = try? await NyutagService(client: account.client).currentAnnouncements() else { return }
        news = fresh
        #if DEBUG
        print("ui-check: новости: \(fresh.count), непрочитанных \(unreadNews)")
        #endif
    }

    // MARK: Стикеры

    /// Имя своего набора в данных учётки: ставится при первом стикере.
    static let stickerPackName = "Нютаг"

    func myStickers() async -> StickerPack {
        guard let account else { return StickerPack(name: Self.stickerPackName, stickers: []) }
        return (try? await Stickers.mine(store: account.store, packName: Self.stickerPackName))
            ?? StickerPack(name: Self.stickerPackName, stickers: [])
    }

    func roomStickers(_ roomID: String) async -> [StickerPack] {
        guard let account else { return [] }
        return (try? await Stickers.inRoom(roomID, store: account.store)) ?? []
    }

    /// Картинка из галереи в свой набор: PNG до 512 точек, загружается открыто (стикер — не секрет).
    func addSticker(png: Data, name: String) async -> Sticker? {
        guard let account else { return nil }
        guard let mxc = try? await account.client.uploadMedia(png, contentType: "image/png", filename: name + ".png") else { return nil }
        try? await media?.store(png, for: mxc)
        let pixels = ImageMemory.pixelSize(png)
        return await addSticker(Sticker(shortcode: name, mxc: mxc, mimetype: "image/png", width: pixels?.width, height: pixels?.height))
    }

    /// Стикер встроенного набора с соёмбо: при первой отправке картинка загружается, адрес запоминается для учётки.
    func soyomboSticker(_ item: SoyomboSticker) async -> Sticker? {
        guard let account, let me else { return nil }
        let key = "nyutag.soyombo.\(SoyomboSticker.version).\(me)"
        var known = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        let side = 512
        if let mxc = known[item.shortcode].flatMap(MXC.init) {
            return Sticker(shortcode: item.shortcode, mxc: mxc, body: item.body, mimetype: "image/png", width: side, height: side)
        }
        guard let png = await Task.detached(priority: .userInitiated, operation: { item.png }).value,
              let mxc = try? await account.client.uploadMedia(png, contentType: "image/png", filename: item.shortcode + ".png") else { return nil }
        try? await media?.store(png, for: mxc)
        known[item.shortcode] = mxc.description
        UserDefaults.standard.set(known, forKey: key)
        return Sticker(shortcode: item.shortcode, mxc: mxc, body: item.body, mimetype: "image/png", width: side, height: side)
    }

    /// Чужой стикер из ленты в свой набор: тот же адрес, без повторной загрузки.
    func addSticker(_ sticker: Sticker) async -> Sticker? {
        guard let account, let me else { return nil }
        do {
            let added = try await account.client.addSticker(sticker, userID: me, packName: Self.stickerPackName, store: account.store)
            revision += 1
            return added
        } catch {
            #if DEBUG
            print("ui-check: стикер не добавился: \(error)")
            #endif
            return nil
        }
    }

    func removeSticker(_ shortcode: String) async -> Bool {
        guard let account, let me else { return false }
        guard (try? await account.client.removeSticker(shortcode, userID: me, store: account.store)) != nil else { return false }
        revision += 1
        return true
    }

    func sendSticker(_ sticker: Sticker, to roomID: String, transactionID: String) async -> String? {
        await post(EventType.sticker, sticker.content, to: roomID, transactionID: transactionID)
    }

    /// Картинка стикера целиком (они маленькие), из кэша.
    func stickerData(_ mxc: MXC) async -> Data? {
        guard let media else { return nil }
        return try? await media.data(mxc)
    }

    /// «Набираю текст»: сервер сам снимет отметку через 20 секунд, если не продлить.
    func setTyping(_ typing: Bool, in roomID: String) async {
        guard let account, let me else { return }
        try? await account.client.setTyping(roomID: roomID, userID: me, typing: typing)
    }

    /// Отметка прочтения: публичная, чтобы у собеседника загорелись две галочки.
    /// Последнее событие комнаты в базе, если оно не своё (вместе с сигналами звонка): отметка прочтения
    /// на нём снимает счётчик сервера целиком.
    func lastForeignEvent(_ roomID: String) async -> String? {
        guard let account, let last = (try? await account.store.events(in: roomID, limit: 1))?.last,
              last.sender != account.session.userID else { return nil }
        return last.eventID
    }

    func markRead(_ roomID: String, upTo eventID: String) async {
        try? await account?.client.setReadMarkers(roomID: roomID, fullyRead: eventID, read: eventID)
    }

    // MARK: Отложенные

    static let scheduledKey = "nyutag.scheduled"

    func schedule(_ text: String, in roomID: String, at date: Date) {
        guard let me else { return }
        setScheduled(scheduled.adding(ScheduledMessage(account: me, roomID: roomID, body: text, sendAt: date)))
    }

    func sendScheduledNow(_ id: String) { setScheduled(scheduled.sendingNow(id)) }
    func dropScheduled(_ id: String) { setScheduled(scheduled.removing(id)) }

    private func setScheduled(_ fresh: ScheduledQueue) {
        guard fresh != scheduled else { return }
        scheduled = fresh
        UserDefaults.standard.set(fresh.data, forKey: Self.scheduledKey)
        Task { await Self.syncReminders(fresh) }
        Task { await sendDueScheduled() }
    }

    /// Обход раз в 5 секунд, пока приложение открыто: в фоне задача спит вместе с ним и догоняет при возврате.
    private func startScheduler() {
        scheduler?.cancel()
        scheduler = Task { [weak self] in
            while !Task.isCancelled {
                await self?.sendDueScheduled()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func sendDueScheduled() async {
        guard let account, let me else { return }
        for message in scheduled.due(account: me) where !sendingScheduled.contains(message.id) {
            guard let room = try? await account.store.room(message.roomID) else { continue }
            if room.membership != .join {
                // Из чата вышли — отправлять некуда.
                setScheduled(scheduled.removing(message.id))
                continue
            }
            sendingScheduled.insert(message.id)
            let eventID = await send(message.body, to: message.roomID, replyTo: nil, transactionID: message.transactionID)
            sendingScheduled.remove(message.id)
            #if DEBUG
            print("ui-check: отложенное \(eventID == nil ? "не ушло, повторю" : "ушло")")
            #endif
            if eventID != nil { setScheduled(scheduled.removing(message.id)) }
        }
    }

    /// Напоминание через 2 минуты после срока: если приложение было закрыто и сообщение не ушло,
    /// человек откроет Нютаг и обход его отправит. Ушло или удалено — напоминание снимаем.
    private static func syncReminders(_ queue: ScheduledQueue) async {
        let center = UNUserNotificationCenter.current()
        let prefix = "nyutag.scheduled."
        let wanted = Set(queue.messages.map { prefix + $0.id })
        let pending = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix(prefix) }
        center.removePendingNotificationRequests(withIdentifiers: pending.filter { !wanted.contains($0) })
        let delivered = await center.deliveredNotifications().map(\.request.identifier).filter { $0.hasPrefix(prefix) }
        center.removeDeliveredNotifications(withIdentifiers: delivered.filter { !wanted.contains($0) })
        let words = Words()
        for message in queue.messages where !pending.contains(prefix + message.id) {
            let content = UNMutableNotificationContent()
            content.title = words(.scheduledReminder)
            content.body = String(message.body.prefix(80))
            content.userInfo = ["room_id": message.roomID]
            let wait = max(1, message.date.timeIntervalSinceNow + 120)
            let request = UNNotificationRequest(identifier: prefix + message.id, content: content,
                                                trigger: UNTimeIntervalNotificationTrigger(timeInterval: wait, repeats: false))
            try? await center.add(request)
        }
    }

    // MARK: Закреп и папки

    func setPinned(_ roomID: String, _ pinned: Bool) async { await change(layout.pinning(roomID, pinned)) }
    func addFolder(_ name: String, with roomID: String?) async { await change(layout.addingFolder(name: name, with: roomID)) }
    func renameFolder(_ id: String, to name: String) async { await change(layout.renamingFolder(id, to: name)) }
    func deleteFolder(_ id: String) async { await change(layout.removingFolder(id)) }
    func place(_ roomID: String, in folderID: String, _ inside: Bool) async { await change(layout.placing(roomID, in: folderID, inside)) }

    /// Показываем сразу; если сервер не принял, возвращаем как было.
    private func change(_ fresh: ChatLayout) async {
        guard let account, let me, fresh != layout else { return }
        let old = layout
        layout = fresh
        layoutWrites += 1
        defer { layoutWrites -= 1 }
        do {
            try await account.client.save(fresh, userID: me, store: account.store)
        } catch {
            #if DEBUG
            print("ui-check: раскладка не записана: \(error)")
            #endif
            if layout == fresh { layout = old }
        }
    }

    // MARK: Избранное

    /// Чат с собой: известный — открываем (имя по умолчанию переводим на язык телефона), иначе заводим новый.
    func openSaved(name: String, topic: String) async -> String? {
        guard let account, let me else { return nil }
        let known = try? await SavedMessages.load(store: account.store)
        if let known, let room = try? await account.store.room(known), room.membership == .join || room.membership == .invite {
            if room.membership == .invite { _ = try? await account.client.join(known) }
            if let title = lines.first(where: { $0.id == known })?.title, SavedMessages.needsRename(title, to: name) {
                _ = try? await account.client.setState(roomID: known, type: EventType.name, content: ["name": .string(name)])
            }
            savedRoom = known
            return known
        }
        let roomID = try? await account.client.createSavedMessages(name: name, topic: topic, userID: me, store: account.store)
        #if DEBUG
        print("ui-check: избранное \(roomID == nil ? "не создано" : "создано")")
        #endif
        if let roomID { savedRoom = roomID }
        return roomID
    }

    // MARK: Профиль

    func profile(of userID: String) async -> Profile? {
        guard let account else { return nil }
        return try? await account.client.profile(userID: userID)
    }

    /// Указан ли свой номер (сам номер сервер не отдаёт); nil — не удалось узнать.
    func hasPhone() async -> Bool? {
        guard let account else { return nil }
        return try? await NyutagService(client: account.client).hasPhone()
    }

    /// 16.12: ссылка-приглашение у вошедшего раньше молча пропадала. Теперь код засчитывается пригласившему.
    func claimInvite(_ code: String, words: Words) async {
        guard let account else { return }
        do {
            _ = try await NyutagService(client: account.client).claimInvite(code)
            inviteClaimNote = words(.claimDone, code)
        } catch {
            let phrase: Phrase = switch error.errcode {
            case "NYUTAG_ALREADY_INVITED": .claimAlready
            case "NYUTAG_CLAIM_TOO_LATE": .claimTooLate
            case "NYUTAG_OWN_CODE": .claimOwn
            case "NYUTAG_UNKNOWN_CODE", "NYUTAG_BAD_CODE", "NYUTAG_CODE_USED", "NYUTAG_CODE_EXPIRED",
                 "NYUTAG_INVITER_LATER": .claimBad
            default: .claimFailed
            }
            inviteClaimNote = words(phrase)
        }
    }

    func setPhone(_ phone: String) async -> Bool {
        guard let account else { return false }
        return (try? await NyutagService(client: account.client).setPhone(phone)) != nil
    }

    /// Имя и «о себе»: отправляем только то, что изменилось.
    func saveProfile(name: String, about: ProfileAbout, was old: Profile) async -> Bool {
        guard let account, let me else { return false }
        do {
            let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty, clean != old.displayName { try await account.client.setDisplayName(userID: me, clean) }
            let edits = about.edits(from: ProfileAbout(profile: old))
            if !edits.isEmpty {
                let api = try await account.client.profileFieldsAPI()
                try await account.client.applyProfileEdits(userID: me, edits, api: api)
            }
            return true
        } catch {
            #if DEBUG
            print("ui-check: профиль не сохранён: \(error)")
            #endif
            return false
        }
    }

    /// Свой аватар: квадратный JPEG загружаем на сервер и записываем адрес в профиль; `nil` — убрать аватар.
    func setAvatar(_ jpeg: Data?) async -> Bool {
        guard let account, let me else { return false }
        do {
            if let jpeg {
                let mxc = try await account.client.uploadMedia(jpeg, contentType: "image/jpeg", filename: "avatar.jpg")
                try await account.client.setAvatarURL(userID: me, mxc.description)
                try? await media?.store(jpeg, for: mxc)
                myAvatarURL = mxc.description
            } else {
                try await account.client.setAvatarURL(userID: me, "")
                myAvatarURL = nil
            }
            #if DEBUG
            print("ui-check: аватар \(myAvatarURL ?? "убран")")
            #endif
            return true
        } catch {
            #if DEBUG
            print("ui-check: аватар не загружен: \(error)")
            #endif
            return false
        }
    }

    /// Квадратная миниатюра аватара. Размер округляем до трёх ступеней, чтобы кэш не множился.
    func avatar(_ url: String, pixels: Int) async -> UIImage? {
        guard let mxc = MXC(url) else { return nil }
        let side = pixels <= 96 ? 96 : pixels <= 192 ? 192 : 384
        let key = "avatar:\(url)#\(side)"
        if let known = ImageMemory.get(key) { return known }
        guard let media, let data = try? await media.data(mxc, size: (side, side), method: .crop) else { return nil }
        guard let image = await Task.detached(priority: .userInitiated, operation: { ImageMemory.downsample(data, maxPixels: side) }).value
        else { return nil }
        ImageMemory.put(image, key)
        return image
    }

    /// Аватар целиком, для показа во весь экран.
    func avatarFull(_ url: String) async -> UIImage? {
        guard let mxc = MXC(url), let media, let data = try? await media.data(mxc) else { return nil }
        return await Task.detached(priority: .userInitiated) { ImageMemory.downsample(data, maxPixels: 2048) }.value
    }

    /// Собеседник личного чата.
    func partner(in roomID: String) async -> String? {
        guard let account, let me else { return nil }
        return try? await People.partner(roomID: roomID, store: account.store, me: me)
    }

    // MARK: Приглашения

    enum InviteFailure: Error { case limit, noNetwork, broken }

    func createInvite() async throws(InviteFailure) -> InviteCode {
        guard let account else { throw .broken }
        do {
            return try await NyutagService(client: account.client).createInvite()
        } catch {
            throw Self.inviteFailure(error)
        }
    }

    func myInvites() async -> [(invite: InviteCode, usedBy: String?)]? {
        guard let account else { return nil }
        return try? await NyutagService(client: account.client).invites()
    }

    func revokeInvite(_ code: String) async -> Bool {
        guard let account else { return false }
        return (try? await NyutagService(client: account.client).revokeInvite(code)) != nil
    }

    private static func inviteFailure(_ error: MatrixError) -> InviteFailure {
        switch error.errcode {
        case "NYUTAG_INVITE_LIMIT", "M_LIMIT_EXCEEDED": return .limit
        default:
            if case .network = error.kind { return .noNetwork }
            return .broken
        }
    }

    // MARK: Контакты

    /// С кем уже есть личный чат.
    func knownPeople() async -> [Person] {
        guard let account, let me else { return [] }
        return (try? await People.known(store: account.store, me: me)) ?? []
    }

    /// Номера из книжки → кто из них в Нютаге. Сервер берёт до 500 номеров за раз.
    func lookup(phones: [String]) async -> [String: String] {
        guard let account else { return [:] }
        let service = NyutagService(client: account.client)
        var found: [String: String] = [:]
        for start in stride(from: 0, to: phones.count, by: 500) {
            let part = Array(phones[start..<min(start + 500, phones.count)])
            guard let matches = try? await service.lookup(phones: part) else { break }
            found.merge(matches) { first, _ in first }
        }
        return found
    }

    func searchPeople(_ term: String) async -> [Person] {
        guard let account, let me else { return [] }
        var found = (try? await account.client.searchUsers(term)) ?? []
        // Набран номер: сервер скажет, чей он. Номер виден только тому, кто его уже знает.
        if term.count(where: \.isNumber) >= 10, People.phoneKey(term) != nil,
           let userID = try? await NyutagService(client: account.client).lookup(phones: [term]).values.first,
           userID != me {
            let name = await profile(of: userID)?.displayName.flatMap { $0.isEmpty ? nil : $0 } ?? ChatDigest.localpart(userID)
            found.removeAll { $0.userID == userID }
            found.insert(Person(userID: userID, name: name, phone: term), at: 0)
        }
        if let server = me.split(separator: ":", maxSplits: 1).last,
           let exact = try? await account.client.person(nick: term, server: String(server)),
           !found.contains(where: { $0.userID == exact.userID }) {
            found.insert(exact, at: 0)
        }
        return found.filter { $0.userID != me }
    }

    /// Личный чат с человеком: свой, если уже есть (приглашение принимаем), иначе новый шифрованный.
    func openDirect(with userID: String) async -> String? {
        guard let account, let me else { return nil }
        if let known = await knownPeople().first(where: { $0.userID == userID }), let roomID = known.directRoom {
            if (try? await account.store.room(roomID))?.membership == .invite {
                guard (try? await account.client.join(roomID)) != nil else { return nil }
            }
            return roomID
        }
        let roomID = try? await account.client.createDirectRoom(userID: me, with: userID)
        #if DEBUG
        print("ui-check: личный чат \(roomID == nil ? "не создан" : "создан")")
        #endif
        return roomID
    }

    // MARK: Сообщества

    enum CommunityJoin: Equatable { case joined, requested, failed }

    /// Каталог сообществ сервера; `nil` — нет связи.
    func findCommunities(_ term: String) async -> [PublicRoom]? {
        guard let account else { return nil }
        let term = term.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            return try await account.client.publicCommunities(search: term.isEmpty ? nil : term, limit: 100).rooms
        } catch {
            #if DEBUG
            print("ui-check: каталог сообществ: \(error)")
            #endif
            return nil
        }
    }

    /// Группы сообщества (дети первого уровня) и можем ли мы их добавлять.
    func communityGroups(_ spaceID: String) async -> (groups: [PublicRoom], canAdd: Bool)? {
        guard let account, let me else { return nil }
        guard let page = try? await account.client.roomHierarchy(roomID: spaceID, maxDepth: 1) else { return nil }
        let groups = page.rooms.map(\.room).filter { $0.roomID != spaceID && !$0.isSpace }
        let power = try? await account.client.state(roomID: spaceID, type: "m.room.power_levels")
        let mine = power?["users"]?[me]?.int ?? power?["users_default"]?.int ?? 0
        let needed = power?["events"]?["m.space.child"]?.int ?? power?["state_default"]?.int ?? 50
        // Создатель комнаты 12-й версии может всё, хотя в power_levels его нет.
        let creator = (try? await account.client.creators(roomID: spaceID))?.contains(me) ?? false
        return (groups, creator || (power != nil && mine >= needed))
    }

    /// Открытое — вступаем сразу, закрытое (`knock`) — подаём заявку.
    func joinCommunity(_ room: PublicRoom) async -> CommunityJoin {
        guard let account else { return .failed }
        do {
            if room.joinRule == "knock" {
                try await account.client.knock(room.roomID, via: server.map { [$0] } ?? [])
                return .requested
            }
            try await account.client.join(room.roomID, via: server.map { [$0] } ?? [])
            await refresh()
            return .joined
        } catch {
            return .failed
        }
    }

    // MARK: Группы и чаты

    /// Новая группа из списка чатов: закрытая комната без шифрования (новички видят историю), участники получают приглашение
    /// (на нашем сервере оно принимается само). Возвращает id комнаты.
    func createGroup(name: String, members: [String]) async -> String? {
        guard let account else { return nil }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        guard let roomID = try? await account.client.createRoom(.init(name: name, invite: members, encrypted: false)) else { return nil }
        #if DEBUG
        print("ui-check: группа «\(name)» создана, приглашено \(members.count)")
        #endif
        await refresh()
        return roomID
    }

    /// Кого можно позвать в группу: все, с кем есть общие чаты.
    func acquaintances() async -> [Person] {
        guard let account, let me else { return [] }
        return (try? await People.acquaintances(store: account.store, me: me)) ?? []
    }

    /// Участники чата, кроме себя.
    func members(of roomID: String) async -> [Person] {
        guard let account, let me else { return [] }
        return (try? await People.members(roomID: roomID, store: account.store, me: me)) ?? []
    }

    /// Позвать людей в группу. Удачно, если позвали всех.
    func invite(_ users: [String], to roomID: String) async -> Bool {
        guard let account else { return false }
        var ok = true
        for user in users where (try? await account.client.invite(roomID: roomID, userID: user)) == nil { ok = false }
        #if DEBUG
        print("ui-check: в группу позвано \(users.count), \(ok ? "все дошли" : "не все дошли")")
        #endif
        return ok
    }

    /// Выйти из чата и забыть его: пропадает из списка и из базы.
    func leaveChat(_ roomID: String) async -> Bool {
        guard let engine, (try? await engine.leave(roomID: roomID, forget: true)) != nil else { return false }
        #if DEBUG
        print("ui-check: чат покинут")
        #endif
        await refresh()
        return true
    }

    func isMuted(_ roomID: String) -> Bool { muted.contains(roomID) }

    /// Чат без звука (или снова со звуком); правило уходит на сервер и ко всем устройствам.
    func setMuted(_ roomID: String, _ quiet: Bool) async -> Bool {
        guard let account else { return false }
        guard (try? await account.client.setRoomMuted(roomID: roomID, quiet, store: account.store)) != nil else { return false }
        if quiet { muted.insert(roomID) } else { muted.remove(roomID) }
        #if DEBUG
        print("ui-check: чат \(quiet ? "без звука" : "со звуком")")
        #endif
        return true
    }

    func leaveCommunity(_ spaceID: String) async -> Bool {
        guard let engine, (try? await engine.leave(roomID: spaceID, forget: true)) != nil else { return false }
        await refresh()
        return true
    }

    /// Новое сообщество: пространство в каталоге сервера; закрытое пускает по заявке. Сразу с общим чатом
    /// `chatName`: без группы вступившим негде писать.
    func createCommunity(name: String, about: String, open: Bool, chatName: String) async -> String? {
        guard let account else { return nil }
        let about = about.trimmingCharacters(in: .whitespacesAndNewlines)
        let options = MatrixClient.CreateRoom(name: name, topic: about.isEmpty ? nil : about, preset: "public_chat",
                                              encrypted: false, roomType: "m.space")
        guard let spaceID = try? await account.client.createRoom(options) else { return nil }
        _ = try? await account.client.setRoomVisibility(roomID: spaceID, public: true)
        if !open {
            _ = try? await account.client.setState(roomID: spaceID, type: "m.room.join_rules", content: ["join_rule": "knock"])
        }
        _ = await createGroup(named: chatName, in: spaceID)
        #if DEBUG
        print("ui-check: сообщество создано, \(open ? "открытое" : "закрытое")")
        #endif
        await refresh()
        return spaceID
    }

    /// Группа сообщества: без шифрования, чтобы вступившие видели историю; войти может любой его участник (`restricted`).
    func createGroup(named name: String, in spaceID: String) async -> String? {
        guard let account, let server else { return nil }
        guard let roomID = try? await account.client.createRoom(.init(name: name, encrypted: false)) else { return nil }
        let rule: JSONValue = ["join_rule": "restricted",
                               "allow": [["type": "m.room_membership", "room_id": .string(spaceID)]]]
        do {
            try await account.client.addSpaceChild(spaceID: spaceID, childID: roomID, via: [server])
            _ = try? await account.client.setSpaceParent(roomID: roomID, spaceID: spaceID, via: [server], canonical: true)
            _ = try? await account.client.setState(roomID: roomID, type: "m.room.join_rules", content: rule)
        } catch {
            _ = try? await account.client.leave(roomID: roomID)
            return nil
        }
        return roomID
    }

    /// Группа из сообщества: уже в ней — просто открываем, иначе входим.
    func joinGroup(_ roomID: String) async -> Bool {
        guard let account else { return false }
        if lines.contains(where: { $0.id == roomID && $0.membership == .join }) { return true }
        return (try? await account.client.join(roomID, via: server.map { [$0] } ?? [])) != nil
    }

    // MARK: Управление группой и сообществом

    /// Всё, что нужно экрану управления: права, состав, оформление, правило входа, закреплённое.
    struct RoomFacts: Equatable {
        var powers: RoomPowers
        var roster: Roster
        var name = ""
        var topic = ""
        var avatarURL: String?
        var joinRule = "invite"
        var pinned: [String] = []

        var isClosed: Bool { joinRule == "knock" }
    }

    /// Права и состав комнаты прямо с сервера (в базе может не быть заявок и блокировок). `nil` — не вышло.
    func facts(_ roomID: String) async -> RoomFacts? {
        guard let account, let powers = await powers(roomID) else { return nil }
        guard let members = try? await account.client.members(roomID: roomID, notMembership: nil) else { return nil }
        let client = account.client
        func content(_ type: String) async -> JSONValue? { try? await client.state(roomID: roomID, type: type) }
        var facts = RoomFacts(powers: powers, roster: Roster(members))
        facts.name = await content(EventType.name)?["name"]?.string ?? ""
        facts.topic = await content(EventType.topic)?["topic"]?.string ?? ""
        facts.avatarURL = await content(EventType.avatar)?["url"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        facts.joinRule = await content("m.room.join_rules")?["join_rule"]?.string ?? "invite"
        facts.pinned = PinnedEvents.ids(await content(PinnedEvents.type))
        return facts
    }

    /// Уровни комнаты вместе с создателями; без события уровней — пустые (всё по умолчанию).
    func powers(_ roomID: String) async -> RoomPowers? {
        guard let account else { return nil }
        guard let creators = try? await account.client.creators(roomID: roomID) else { return nil }
        let levels = try? await account.client.state(roomID: roomID, type: EventType.powerLevels)
        return RoomPowers(powerLevels: levels, creators: creators)
    }

    /// Права и закреплённое из своей базы: для чата, который пересобирается на каждом обновлении.
    func localPowers(_ roomID: String) async -> (powers: RoomPowers, pinned: [String])? {
        guard let account, let powers = try? await RoomPowers.local(roomID: roomID, store: account.store) else { return nil }
        let pinned = PinnedEvents.ids(try? await account.store.state(roomID, type: PinnedEvents.type, stateKey: ""))
        return (powers, pinned)
    }

    private func setRoomState(_ roomID: String, _ type: String, _ content: JSONValue) async -> Bool {
        guard let account, (try? await account.client.setState(roomID: roomID, type: type, content: content)) != nil else { return false }
        #if DEBUG
        print("ui-check: управление: \(type) записано")
        #endif
        await refresh()
        return true
    }

    func setRoomName(_ name: String, in roomID: String) async -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return false }
        return await setRoomState(roomID, EventType.name, ["name": .string(name)])
    }

    func setRoomTopic(_ topic: String, in roomID: String) async -> Bool {
        await setRoomState(roomID, EventType.topic, ["topic": .string(topic.trimmingCharacters(in: .whitespacesAndNewlines))])
    }

    /// Фото группы: квадратный JPEG на сервер и в `m.room.avatar`; `nil` — убрать фото.
    func setRoomPhoto(_ jpeg: Data?, in roomID: String) async -> Bool {
        guard let account else { return false }
        guard let jpeg else { return await setRoomState(roomID, EventType.avatar, [:]) }
        guard let mxc = try? await account.client.uploadMedia(jpeg, contentType: "image/jpeg", filename: "room.jpg") else { return false }
        try? await media?.store(jpeg, for: mxc)
        return await setRoomState(roomID, EventType.avatar, ["url": .string(mxc.description)])
    }

    /// Назначить или снять админа. Уровни берём свежими: иначе затрём чужое назначение, сделанное только что.
    func setLevel(_ userID: String, to level: Int, in roomID: String) async -> Bool {
        guard let me, let powers = await powers(roomID), powers.canSetLevel(me, userID, to: level) else { return false }
        return await setRoomState(roomID, EventType.powerLevels, powers.setting(userID, to: level))
    }

    func setOnlyAdminsWrite(_ on: Bool, in roomID: String) async -> Bool {
        guard let powers = await powers(roomID) else { return false }
        return await setRoomState(roomID, EventType.powerLevels, powers.writing(onlyAdmins: on))
    }

    /// Сообщество открытое (входят сразу) или закрытое (по заявке).
    func setClosed(_ closed: Bool, community spaceID: String) async -> Bool {
        await setRoomState(spaceID, "m.room.join_rules", ["join_rule": .string(closed ? "knock" : "public")])
    }

    /// Группы сообщества, где можно навести порядок вслед за сообществом.
    private func childRooms(_ spaceID: String) async -> [String] {
        guard let account, let page = try? await account.client.roomHierarchy(roomID: spaceID, maxDepth: 1) else { return [] }
        return page.rooms.map(\.room).filter { $0.roomID != spaceID && !$0.isSpace }.map(\.roomID)
    }

    /// Удалить из группы. Из сообщества — заодно из его групп: иначе человек остаётся в общем чате.
    func remove(_ userID: String, from roomID: String, community: Bool) async -> Bool {
        guard let account, (try? await account.client.kick(roomID: roomID, userID: userID)) != nil else { return false }
        if community {
            for child in await childRooms(roomID) { _ = try? await account.client.kick(roomID: child, userID: userID) }
        }
        return true
    }

    /// Заблокировать: вернуться сам не сможет. В сообществе — и во всех его группах.
    func ban(_ userID: String, in roomID: String, community: Bool) async -> Bool {
        guard let account, (try? await account.client.ban(roomID: roomID, userID: userID)) != nil else { return false }
        if community {
            for child in await childRooms(roomID) { _ = try? await account.client.ban(roomID: child, userID: userID) }
        }
        return true
    }

    func unban(_ userID: String, in roomID: String, community: Bool) async -> Bool {
        guard let account, (try? await account.client.unban(roomID: roomID, userID: userID)) != nil else { return false }
        if community {
            for child in await childRooms(roomID) { _ = try? await account.client.unban(roomID: child, userID: userID) }
        }
        return true
    }

    /// Заявка в закрытое сообщество: одобрить — пригласить (на нашем сервере вход примется сам), отклонить — отказ.
    func answerRequest(_ userID: String, in spaceID: String, accept: Bool) async -> Bool {
        guard let account else { return false }
        if accept { return (try? await account.client.invite(roomID: spaceID, userID: userID)) != nil }
        return (try? await account.client.kick(roomID: spaceID, userID: userID)) != nil
    }

    /// Закрепить или открепить реплику: новое закреплённое — первым.
    func pin(_ eventID: String, _ pinned: Bool, in roomID: String) async -> Bool {
        guard let account else { return false }
        let now = try? await account.client.state(roomID: roomID, type: PinnedEvents.type)
        return await setRoomState(roomID, PinnedEvents.type, PinnedEvents.pinning(eventID, pinned, in: now))
    }

    /// Домен своей учётки: через него входим в комнаты сервера.
    private var server: String? { me?.split(separator: ":", maxSplits: 1).last.map(String.init) }

    #if DEBUG
    /// Самопроверка: свой шифрованный чат без участников, чтобы пробные реплики никому не уходили.
    func ensurePrivateRoom(named name: String) async {
        guard let account, !lines.contains(where: { $0.title == name }) else { return }
        let id = try? await account.client.createRoom(.init(name: name))
        print("ui-check: свой чат \(id == nil ? "не создан" : "создан")")
    }
    #endif

    // MARK: Внутреннее

    /// Расшифровка для списка и ленты через общий кэш: одно событие не открываем дважды.
    private func opener() -> @Sendable (Event, String) async -> Event? {
        let machine = machine
        let opened = opened
        return { event, roomID in
            guard let id = event.eventID else { return nil }
            if let known = await opened.get(id) { return known }
            guard let machine, let clear = try? await machine.decrypt(event, roomID: roomID).event else { return nil }
            await opened.put(clear, id: id)
            return clear
        }
    }

    private func start(_ account: SignedInAccount, password: String?) async {
        self.account = account
        me = account.session.userID
        let engine = SyncEngine(client: account.client, store: account.store, session: account.session)
        self.engine = engine
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        media = try? MediaCache(client: account.client, directory: caches.appending(path: "media", directoryHint: .isDirectory))
        rulesAccepted = UserDefaults.standard.integer(forKey: Self.rulesKey(account.session.userID)) >= Self.rulesVersion
        phase = .signedIn
        await refresh()
        Task { [weak self] in
            let profile = try? await account.client.profile(userID: account.session.userID)
            if let self, me == account.session.userID { myAvatarURL = profile?.avatarURL }
        }
        do {
            let machine = try await CryptoMachine(client: account.client, store: account.store, session: account.session)
            self.machine = machine
            await engine.addObserver(machine)
            _ = try? await machine.publishKeys(serverCount: nil)
            if let password {
                // Пароль уже проверен сервером: им же запираем или открываем хранилище ключей. Заперто не им —
                // заводим новое под паролем (владелец 23.10: ключ восстановления не спрашиваем никогда).
                history = try? await machine.unlockWithPassword(password)
                if history != nil { Self.forgetLockedHistory(account.session.userID) }
                #if DEBUG
                print("ui-check: история по паролю: \(history.map { "\($0)" } ?? "ошибка")")
                #endif
            } else {
                historyNeedsSignIn = Self.rememberedHistory(for: account.session.userID)
            }
        } catch {
            // Без машины переписка в шифрованных чатах остаётся под замком, остальное работает.
        }
        Task { [weak self] in await self?.enablePush() }
        Task { [weak self] in await self?.loadNews() }
        if let voip = CallRinger.shared.voipToken { Task { [weak self] in await self?.enableVoip(voip) } }
        #if DEBUG
        print("ui-check: это устройство \(account.session.deviceID)")
        #endif
        startCalls(account)
        startScheduler()
        let updates = await engine.updates()
        pump = Task { [weak self] in
            for await update in updates {
                #if DEBUG
                if !update.response.toDevice.isEmpty, let failure = await self?.machine?.lastToDeviceFailure {
                    print("ui-check: to-device сбой: \(failure)")
                }
                #endif
                self?.noteTyping(update.response)
                self?.notePresence(update.response)
                await self?.absorbCalls(update.response)
                await self?.followDeviceCheck()
                await self?.refresh()
                self?.revision += 1
            }
        }
        await engine.start()
        await refresh()
        Task { await dropForgotten() }
    }

    /// Чаты, удалённые на другом устройстве, убираем из списка: /sync о них молчит.
    func dropForgotten() async {
        guard let engine, let gone = try? await engine.dropForgotten(), !gone.isEmpty else { return }
        #if DEBUG
        print("ui-check: покинуты на другом устройстве: \(gone.count)")
        #endif
        await refresh()
        revision += 1
    }

    /// Пушер звонков: токен PushKit приходит сам по себе, раньше или позже входа. Вместе с ним — правило,
    /// по которому сервер вообще отдаёт будильник шлюзу.
    func enableVoip(_ token: Data) async {
        guard let client = account?.client else { return }
        let language = Locale.current.language.languageCode?.identifier ?? "ru"
        do {
            try await client.ensureRingPushRule()
            try await client.registerVoipPush(token: token, environment: PushDoor.environment,
                                              deviceName: "Нютаг iPhone", language: language)
            #if DEBUG
            print("ui-check: VoIP-пушер записан, \(ApplePusher.voipAppID(PushDoor.environment))")
            #endif
        } catch {
            #if DEBUG
            print("ui-check: VoIP-пушер не записан: \(error)")
            #endif
        }
    }

    /// Пушер на сервере: при каждом запуске, повтор с тем же токеном только обновляет запись.
    private func enablePush() async {
        guard let client = account?.client, let token = await PushDoor.shared.requestToken() else { return }
        let language = Locale.current.language.languageCode?.identifier ?? "ru"
        do {
            try await client.registerApplePush(token: token, environment: PushDoor.environment,
                                               deviceName: "Нютаг iPhone", language: language)
            #if DEBUG
            print("ui-check: пушер записан, \(ApplePusher.appID(PushDoor.environment))")
            #endif
        } catch {
            #if DEBUG
            print("ui-check: пушер не записан: \(error)")
            #endif
        }
    }

    // MARK: Звонки

    enum CallKind { case none, direct, group }

    /// Позвонить в комнату: один на один, если в ней ровно один кроме нас, иначе групповой (только голос).
    func startCall(in roomID: String, video: Bool = false) async {
        switch await callKind(roomID) {
        case .direct:
            guard let peer = await callPeer(roomID) else { return }
            await calls.dial(roomID: roomID, peer: peer, video: video)
        case .group:
            await calls.dialGroup(roomID: roomID)
        case .none:
            break
        }
    }

    /// Групповой — в любой группе: ключи кадров идут шифром комнаты и в открытой (см. `postSignal`).
    func callKind(_ roomID: String) async -> CallKind {
        guard let account, let me else { return .none }
        let members = (try? await account.store.state(roomID, type: EventType.member)) ?? []
        let others = members.filter {
            $0.stateKey != me && ["join", "invite"].contains($0.content["membership"]?.string ?? "")
        }
        if others.count == 1 { return .direct }
        return others.count > 1 ? .group : .none
    }

    /// Имя участника комнаты для экрана группового звонка.
    func memberName(_ roomID: String, _ user: String) async -> String {
        let members = (try? await account?.store.state(roomID, type: EventType.member)) ?? []
        let name = members.first { $0.stateKey == user }?.content["displayname"]?.string ?? ""
        return name.isEmpty ? ChatDigest.localpart(user) : name
    }

    func callPeer(_ roomID: String) async -> String? {
        guard let account, let me else { return nil }
        let members = (try? await account.store.state(roomID, type: EventType.member)) ?? []
        let others = members.filter {
            $0.stateKey != me && ["join", "invite"].contains($0.content["membership"]?.string ?? "")
        }
        return others.count == 1 ? others[0].stateKey : nil
    }

    private struct CallPostFailure: Error {}

    private func startCalls(_ account: SignedInAccount) {
        let client = account.client
        // Звук включает CallKit; без него (симулятор) — сами.
        let ownAudio = CallRinger.shared.bypass
        var env = CallEnvironment(
            me: account.session.userID, deviceID: account.session.deviceID,
            post: { [weak self] signal, roomID in
                guard let self, await self.postSignal(signal, to: roomID) else { throw CallPostFailure() }
            },
            openTransport: { slot in await RelayLink.open(client: client, slot: slot) },
            makeVoice: {
                DeviceVoice(managesSession: ownAudio, log: { line in
                    #if DEBUG
                    print("ui-check: \(line)")
                    #endif
                })
            })
        // «У меня звонит» — открытым сообщением всем устройствам звонящего: в нём только номер звонка и комната.
        env.notify = { signal, user in
            let sent = (try? await client.sendToDevice(type: signal.eventType, messages: [user: ["*": signal.content]])) != nil
            #if DEBUG
            print("ui-check: сигнал \(signal.eventType) \(sent ? "ушёл" : "не ушёл")")
            #else
            _ = sent
            #endif
        }
        env.makeCamera = {
            #if DEBUG
            if ProcessInfo.processInfo.environment["NYUTAG_UI_FAKE_CAMERA"] != nil { return StripeCamera() }
            #endif
            guard DeviceCamera.available else { return nil }
            return DeviceCamera(log: { line in
                #if DEBUG
                print("ui-check: \(line)")
                #endif
            })
        }
        calls.name = { [weak self] roomID, peer in
            let title = self?.lines.first { $0.id == roomID }?.title ?? ""
            return title.isEmpty ? peer : title
        }
        calls.memberName = { [weak self] roomID, user in
            await self?.memberName(roomID, user) ?? ChatDigest.localpart(user)
        }
        calls.attach(CallCenter(env))
        #if DEBUG
        if let room = ProcessInfo.processInfo.environment["NYUTAG_UI_CALL_ROOM"] {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(10))
                print("ui-check: звонок из хука, вид \(String(describing: await self?.callKind(room)))")
                await self?.startCall(in: room, video: ProcessInfo.processInfo.environment["NYUTAG_UI_CALL_VIDEO"] != nil)
            }
        }
        #endif
    }

    /// Будильник идёт открытым всегда (по нему шлюз шлёт VoIP-пуш), остальное — шифром комнаты,
    /// даже если сама комната открыта: в `call.join` лежит ключ кадров, серверу его видеть нельзя.
    private func postSignal(_ signal: CallSignal, to roomID: String) async -> Bool {
        guard let account else { return false }
        if !signal.wantsRoomEncryption {
            return (try? await account.client.send(roomID: roomID, type: signal.eventType, content: signal.content,
                                                    transactionID: TransactionID.make())) != nil
        }
        var sent = false
        if let machine {
            sent = (try? await machine.sendEncrypted(roomID: roomID, type: signal.eventType, content: signal.content,
                                                     transactionID: TransactionID.make())) != nil
        }
        #if DEBUG
        print("ui-check: сигнал \(signal.eventType) \(sent ? "ушёл" : "не ушёл")")
        #endif
        return sent
    }

    /// Сигналы звонков из свежей синхронизации. Старше двух минут не смотрим: звонок уже кончился, а расшифровка
    /// всей истории первой синхронизации стоила бы дорого. Ключ сеанса нового устройства собеседника часто
    /// приходит синхронизацией позже самого сигнала: нераскрытые свежие события пробуем снова при следующих.
    private func absorbCalls(_ response: SyncResponse) async {
        for event in response.toDevice {
            guard let message = CallMessage(toDevice: event) else { continue }
            #if DEBUG
            print("ui-check: пришёл сигнал \(event.type) с устройства")
            #endif
            await calls.absorb(message)
        }
        let open = opener()
        let fresh = Int(Date().timeIntervalSince1970 * 1000) - 120_000
        let waiting = lockedSignals.filter { ($0.event.originServerTS ?? 0) > fresh }
        lockedSignals = []
        var arrived: [(event: Event, roomID: String)] = waiting
        for (roomID, room) in response.joined {
            for event in room.timeline.events where (event.originServerTS ?? 0) > fresh {
                arrived.append((event, roomID))
            }
        }
        for (event, roomID) in arrived {
            var clear = event
            if event.type == EventType.encrypted {
                guard let opened = await open(event, roomID) else {
                    if lockedSignals.count < 64 { lockedSignals.append((event, roomID)) }
                    #if DEBUG
                    print("ui-check: свежее зашифрованное из \(roomID.prefix(8))… не раскрыто")
                    #endif
                    continue
                }
                clear = opened
            }
            guard let message = CallMessage(clear, roomID: roomID) else { continue }
            #if DEBUG
            if waiting.contains(where: { $0.event.eventID == event.eventID }) {
                print("ui-check: сигнал \(clear.type) раскрыт со второй попытки")
            }
            print("ui-check: пришёл сигнал \(clear.type) из \(roomID.prefix(8))…")
            #endif
            await calls.absorb(message)
        }
    }

    private func noteTyping(_ response: SyncResponse) {
        guard let me else { return }
        for (roomID, room) in response.joined {
            guard let who = Relations.typing(room.ephemeral, me: me) else { continue }
            if who.isEmpty { typing.removeValue(forKey: roomID) } else if typing[roomID] != who { typing[roomID] = who }
        }
    }

    private func notePresence(_ response: SyncResponse) {
        let fresh = Relations.presence(response.presence)
        guard !fresh.isEmpty else { return }
        presence.merge(fresh) { $1 }
    }

    private func stop() async {
        await calls.detach()
        scheduler?.cancel()
        scheduler = nil
        pump?.cancel()
        pump = nil
        await engine?.stop()
        engine = nil
        machine = nil
    }

    /// Значок ставит и пуш: в нём счёт сервера, а сервер считает непрочитанными и сигналы звонка, и прочитанное
    /// на другом устройстве до следующего пуша. Поэтому при каждом пересчёте списка ставим свой счёт.
    private func setBadge() {
        let count = lines.filter { !muted.contains($0.id) }.reduce(0) { $0 + $1.unread }
        guard count != badge else { return }
        badge = count
        UNUserNotificationCenter.current().setBadgeCount(count)
    }

    private func refresh() async {
        guard let account, let me else { return }
        if let list = try? await IgnoredUsers.load(store: account.store), list != ignored { ignored = list }
        if let quiet = try? await MutedRooms.load(store: account.store), quiet != muted { muted = quiet }
        if var fresh = try? await ChatDigest.lines(store: account.store, me: me, ignored: ignored, decrypt: opener()) {
            if filterWords { fresh = fresh.map { $0.lastIsMine ? $0 : ($0.filtered() ?? $0) } }
            let chats = fresh.filter { !$0.isSpace }
            let spaces = fresh.filter { $0.isSpace && $0.membership == .join }
            if chats != lines { lines = chats }
            if spaces != communities { communities = spaces }
            setBadge()
        }
        if layoutWrites == 0, let saved = try? await ChatLayout.load(store: account.store), layoutWrites == 0, saved != layout {
            layout = saved
        }
        if let saved = try? await SavedMessages.load(store: account.store), saved != savedRoom { savedRoom = saved }
        await acceptInvites()
        Task { [weak self] in await self?.indexSearch() }
    }

    /// Сервер закрытый, чужих на нём нет: приглашение от участника принимаем сразу, как в Telegram.
    /// Новая переписка или группа появляется в списке готовой, без «Вас приглашают».
    private func acceptInvites() async {
        guard let account, let invited = try? await account.store.rooms(membership: .invite) else { return }
        for room in invited where !autoJoined.contains(room.id) {
            autoJoined.insert(room.id)
            let joined = (try? await account.client.join(room.id)) != nil
            #if DEBUG
            print("ui-check: приглашение \(room.id) \(joined ? "принято" : "не принято")")
            #else
            _ = joined
            #endif
        }
    }

    static func needsResolve(_ identifier: String) -> Bool {
        if identifier.hasPrefix("@") { return false }
        if identifier.contains("@") { return true }
        let digits = identifier.filter(\.isNumber)
        return digits.count >= 7 && identifier.allSatisfy { $0.isNumber || "+-() ".contains($0) }
    }

    static func failure(_ error: MatrixError) -> SignInFailure {
        if error.status == 429 || error.errcode == "M_LIMIT_EXCEEDED" { return .tooOften }
        if error.errcode == "M_FORBIDDEN" || error.errcode == "M_NOT_FOUND" || error.status == 403 { return .wrongPassword }
        if case .network = error.kind { return .noNetwork }
        // Закрытую дверь (заперли между проверкой и запросом) URLSession отдаёт как отмену.
        if case .cancelled = error.kind { return .noNetwork }
        return .broken
    }
}

/// Готовый к отправке файл: картинка уже пережата, у неё известны размеры.
struct OutgoingFile: Sendable {
    let data: Data
    let name: String
    let mimetype: String
    var width: Int?
    var height: Int?
    /// Исчезающее фото: один просмотр у получателя.
    var viewOnce = false
    /// У видео: кадр-миниатюра (JPEG) и длительность в мс.
    var thumbnail: Data?
    var duration: Int?
    /// Голосовое: волна 0…1024 (`m.audio` с пометкой голосового).
    var voice: [Int]?
}

/// Расшифрованные последние реплики: список перестраивается на каждый /sync, расшифровывать заново незачем.
/// Неудачи не запоминаем: ключ может прийти со следующей синхронизацией.
actor OpenedCache {
    private var events: [String: Event] = [:]

    func get(_ eventID: String) -> Event? { events[eventID] }

    func put(_ event: Event, id: String) {
        if events.count > 2000 { events.removeAll(keepingCapacity: true) }
        events[id] = event
    }
}
