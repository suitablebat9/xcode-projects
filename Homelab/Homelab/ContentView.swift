import SwiftUI
import Combine
import UserNotifications

// MARK: - Notifications

final class NotificationManager: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationManager()
    private override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
    }

    func requestAuthorization() {
        UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
                if let error = error {
                    print("Notification authorization error:", error)
                } else {
                    print("Notifications granted:", granted)
                }
            }
    }

    func sendDriveAlert(maxTemp: Int, limit: Int) {
        let content = UNMutableNotificationContent()
        content.title = "Drive temperature alert"
        content.body = "A drive reached \(maxTemp)°C"
        content.sound = .default

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 0.5, repeats: false)
        let request = UNNotificationRequest(
            identifier: "drive.alert.\(UUID().uuidString)",
            content: content,
            trigger: trigger
        )
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }

    // Present banner/sound even if the app is foreground
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }
}

// MARK: - Drive Data

struct DriveData: Identifiable, Decodable {
    let id = UUID()
    let timestamp: String
    let drive1Temp: Int
    let drive2Temp: Int
    let drive1Count: Int
    let drive2Count: Int
    let fanSpeed: Int? // 0–100, optional (only if server provides a 6th value)
}

enum DecodableValue: Decodable {
    case string(String)
    case int(Int)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let v = try? container.decode(String.self) {
            self = .string(v)
        } else if let v = try? container.decode(Int.self) {
            self = .int(v)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported type"
            )
        }
    }
}

@MainActor
class DriveViewModel: ObservableObject {
    @Published var data: DriveData?
    @Published var isLoading: Bool = false
    @Published var hasError: Bool = false
    @Published var retrySecondsLeft: Double = 0
    @Published var isRetrying: Bool = false

    // Server full URL (set by Settings)
    @Published var serverURLString: String = ""

    var interval: TimeInterval = 10
    let fetchTimeout: TimeInterval = 5
    let retryInterval: TimeInterval = 3

    private var pollingTask: Task<Void, Never>?
    private var spinnerTimer: Timer?
    @Published var spinnerAngle: Double = 0

    var timeUntilNextFetch: TimeInterval = 0 {
        didSet { objectWillChange.send() }
    }

    private var mainTimer: Timer?
    private var nextFetchDate: Date?

    // Build URL by adding https:// if missing. Require a "drive" path component.
    private func makeDriveURL() -> URL? {
        let raw = serverURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        let withScheme = raw.contains("://") ? raw : "https://\(raw)"
        guard let url = URL(string: withScheme) else { return nil }
        // Require that one of the path components is "drive"
        if !url.pathComponents.map({ $0.lowercased() }).contains("drive") {
            return nil
        }
        return url
    }

    func fetch() async {
        isLoading = true
        defer { isLoading = false }
        guard let url = makeDriveURL() else {
            // Invalid or incomplete URL; show error so user knows to fix it
            self.hasError = true
            self.isRetrying = false
            return
        }

        do {
            let (rawData, _) = try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
                group.addTask {
                    try await URLSession.shared.data(from: url)
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(self.fetchTimeout * 1_000_000_000))
                    throw URLError(.timedOut)
                }
                guard let result = try await group.next() else { throw URLError(.unknown) }
                group.cancelAll()
                return result
            }

            let decoded = try JSONDecoder().decode([[DecodableValue]].self, from: rawData)

            if let first = decoded.first,
               (5...6).contains(first.count),
               case .string(let ts) = first[0],
               case .int(let t1) = first[1],
               case .int(let t2) = first[2],
               case .int(let sc) = first[3],
               case .int(let ec) = first[4] {

                var fan: Int? = nil
                if first.count >= 6, case .int(let f) = first[5] {
                    // Clamp to 0–100 just in case
                    fan = max(0, min(100, f))
                }

                self.data = DriveData(
                    timestamp: ts,
                    drive1Temp: t1,
                    drive2Temp: t2,
                    drive1Count: sc,
                    drive2Count: ec,
                    fanSpeed: fan
                )
                self.hasError = false
                self.isRetrying = false
            } else {
                self.handleError()
            }

        } catch {
            print("Fetch or timeout error:", error)
            self.handleError()
        }
    }

    private func handleError() {
        self.hasError = true
        self.isRetrying = true
        self.startRetryCountdown()
    }

    func startPolling(every interval: TimeInterval = 10) {
        self.interval = interval
        pollingTask?.cancel()
        mainTimer?.invalidate()
        isRetrying = false
        hasError = false
        nextFetchDate = Date().addingTimeInterval(interval)
        updateTimeUntilNextFetch()
        mainTimer = Timer.scheduledTimer(withTimeInterval: 1.0/30.0, repeats: true) { [weak self] _ in
            self?.updateTimeUntilNextFetch()
        }
        pollingTask = Task {
            while !Task.isCancelled {
                await fetch()
                if hasError { break }
                nextFetchDate = Date().addingTimeInterval(interval)
                updateTimeUntilNextFetch()
                try? await Task.sleep(for: .seconds(interval))
            }
        }
        stopSpinner()
    }

    func updateTimeUntilNextFetch() {
        let now = Date()
        if let nextFetchDate = nextFetchDate, !hasError {
            timeUntilNextFetch = max(nextFetchDate.timeIntervalSince(now), 0)
        } else {
            timeUntilNextFetch = 0
        }
    }

    func stopPolling() {
        pollingTask?.cancel()
        pollingTask = nil
        stopSpinner()
        mainTimer?.invalidate()
        mainTimer = nil
    }

    func manualRefresh() {
        Task {
            await fetch()
            if hasError {
                startRetryCountdown()
            } else {
                nextFetchDate = Date().addingTimeInterval(interval)
                updateTimeUntilNextFetch()
            }
        }
    }

    private func startRetryCountdown() {
        retrySecondsLeft = retryInterval
        stopSpinner()
        mainTimer?.invalidate()
        mainTimer = Timer.scheduledTimer(withTimeInterval: 1.0/30.0, repeats: true) { [weak self] _ in
            self?.retryTick()
        }
        startSpinner()
    }

    private func retryTick() {
        retrySecondsLeft -= 1.0/30.0
        if retrySecondsLeft <= 0 {
            retrySecondsLeft = 0
            mainTimer?.invalidate()
            mainTimer = nil
            isRetrying = false
            Task {
                await self.fetch()
                if self.hasError {
                    self.startRetryCountdown()
                } else {
                    self.nextFetchDate = Date().addingTimeInterval(interval)
                    self.updateTimeUntilNextFetch()
                    self.startPolling(every: interval)
                }
            }
        }
    }

    private func startSpinner() {
        spinnerTimer?.invalidate()
        spinnerTimer = Timer.scheduledTimer(withTimeInterval: 1.0/60.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.spinnerAngle += 3.0
            if self.spinnerAngle > 360 { self.spinnerAngle -= 360 }
            self.objectWillChange.send()
        }
    }

    private func stopSpinner() {
        spinnerTimer?.invalidate()
        spinnerTimer = nil
    }

    deinit {
        pollingTask?.cancel()
        spinnerTimer?.invalidate()
        mainTimer?.invalidate()
    }
}

// MARK: - Govee Device Control

enum GoveePowerState: String {
    case on = "on"
    case off = "off"
}

@MainActor
class GoveeDeviceViewModel: ObservableObject {
    @Published var state: GoveePowerState? = nil
    @Published var isLoading: Bool = false
    @Published var errorMessage: String? = nil

    var apiKey: String
    let device: String
    let model: String
    let deviceName: String

    init(apiKey: String, device: String, model: String, deviceName: String) {
        self.apiKey = apiKey
        self.device = device
        self.model = model
        self.deviceName = deviceName
    }

    func setPower(_ power: GoveePowerState) {
        Task { await setPowerAsync(power) }
    }

    func setPowerAsync(_ power: GoveePowerState) async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        guard let url = URL(string: "https://developer-api.govee.com/v1/devices/control") else {
            errorMessage = "Bad URL"
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue(apiKey, forHTTPHeaderField: "Govee-API-Key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "device": device,
            "model": model,
            "cmd": [
                "name": "turn",
                "value": power.rawValue
            ]
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [])

        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                errorMessage = "HTTP Error"
                return
            }
            state = power
        } catch {
            errorMessage = (error as NSError).localizedDescription
        }
    }
}

// MARK: - Govee Devices Fetch/Settings

struct GoveeDevicesResponse: Decodable {
    let data: GoveeDevicesData
    let message: String
    let code: Int
}

struct GoveeDevicesData: Decodable {
    let devices: [GoveeDeviceInfo]
}

struct GoveeDeviceInfo: Codable, Identifiable, Hashable {
    let device: String
    let model: String
    let deviceName: String
    let controllable: Bool
    let retrievable: Bool
    let supportCmds: [String]

    var id: String { device + "|" + model }
}

struct SavedGoveeDevice: Codable, Identifiable, Hashable {
    let device: String
    let model: String
    let deviceName: String // original name from API
    var customName: String? // user-provided; nil/empty => use original
    var id: String { device + "|" + model }

    var displayName: String {
        let trimmed = (customName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? deviceName : trimmed
    }
}

@MainActor
class SettingsViewModel: ObservableObject {
    @Published var apiKey: String = ""
    @Published var tempLimit: Int = 40
    @Published var alertTempLimit: Int = 50
    @Published var driveRefreshSeconds: Int = 10
    @Published var serverURL: String = ""   // Full endpoint URL (include /drive)

    // Discovery UI state
    @Published var discoveredDevices: [GoveeDeviceInfo] = []
    @Published var fetchError: String? = nil
    @Published var showDiscovery: Bool = false

    // No auto-save on change; we persist only when Save is tapped.
    @Published var selectedDevices: [SavedGoveeDevice] = []

    private enum Keys {
        static let apiKey = "govee.apiKey"
        static let tempLimit = "drive.tempLimit"
        static let alertTempLimit = "drive.alertTempLimit"
        static let selectedDevices = "govee.selectedDevices"
        static let driveRefreshSeconds = "drive.refreshSeconds"
        static let serverURL = "drive.serverURL"
    }

    private let defaults = UserDefaults.standard

    init() {
        load()
    }

    private func load() {
        apiKey = defaults.string(forKey: Keys.apiKey) ?? ""
        let storedLimit = defaults.integer(forKey: Keys.tempLimit)
        tempLimit = storedLimit == 0 ? 40 : storedLimit

        let storedAlert = defaults.integer(forKey: Keys.alertTempLimit)
        alertTempLimit = storedAlert == 0 ? 50 : storedAlert

        let storedRefresh = defaults.integer(forKey: Keys.driveRefreshSeconds)
        driveRefreshSeconds = storedRefresh == 0 ? 10 : storedRefresh

        serverURL = defaults.string(forKey: Keys.serverURL) ?? ""

        if let data = defaults.data(forKey: Keys.selectedDevices) {
            if let decoded = try? JSONDecoder().decode([SavedGoveeDevice].self, from: data) {
                selectedDevices = decoded
            }
        }
    }

    func save() {
        defaults.set(apiKey, forKey: Keys.apiKey)
        defaults.set(tempLimit, forKey: Keys.tempLimit)
        defaults.set(alertTempLimit, forKey: Keys.alertTempLimit)
        defaults.set(driveRefreshSeconds, forKey: Keys.driveRefreshSeconds)
        defaults.set(serverURL, forKey: Keys.serverURL)
        saveSelectedDevices()
    }

    func saveSelectedDevices() {
        if let data = try? JSONEncoder().encode(selectedDevices) {
            defaults.set(data, forKey: Keys.selectedDevices)
        }
    }

    func clearDiscovery() {
        discoveredDevices = []
        fetchError = nil
        showDiscovery = false
    }

    func isSelected(_ info: GoveeDeviceInfo) -> Bool {
        selectedDevices.contains { $0.id == info.id }
    }

    func updateSelection(for info: GoveeDeviceInfo, selected: Bool) {
        if selected {
            if !isSelected(info) {
                selectedDevices.append(
                    SavedGoveeDevice(device: info.device, model: info.model, deviceName: info.deviceName, customName: nil)
                )
            }
        } else {
            selectedDevices.removeAll { $0.id == info.id }
        }
    }

    func setCustomName(for id: String, to newValue: String) {
        guard let idx = selectedDevices.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
        selectedDevices[idx].customName = trimmed.isEmpty ? nil : newValue
    }

    // NEW: move handler for reordering
    func moveSelectedDevices(from source: IndexSet, to destination: Int) {
        selectedDevices.move(fromOffsets: source, toOffset: destination)
    }

    func fetchDevices() async {
        fetchError = nil
        discoveredDevices = []

        guard !apiKey.isEmpty else {
            fetchError = "Enter API key first."
            return
        }
        guard let url = URL(string: "https://developer-api.govee.com/v1/devices") else {
            fetchError = "Bad URL."
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "Govee-API-Key")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                fetchError = "HTTP error."
                return
            }
            let decoded = try JSONDecoder().decode(GoveeDevicesResponse.self, from: data)
            // Keep only controllable devices that support "turn"
            let filtered = decoded.data.devices.filter { $0.controllable && $0.supportCmds.contains("turn") }
            discoveredDevices = filtered.sorted { $0.deviceName.localizedCaseInsensitiveCompare($1.deviceName) == .orderedAscending }
        } catch {
            fetchError = (error as NSError).localizedDescription
        }
    }
}

// MARK: - UI Pieces

struct ProgressIndicator: View {
    var progress: Double
    var color: Color
    var size: CGFloat = 22

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.gray.opacity(0.18), lineWidth: 4)
                .frame(width: size, height: size)
            Circle()
                .trim(from: 0, to: min(max(progress, 0), 1))
                .stroke(color, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .frame(width: size, height: size)
                .animation(.linear(duration: 0.1), value: progress)
        }
    }
}

struct RotatingIndicator: View {
    var color: Color
    var angle: Double
    var size: CGFloat = 22

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.gray.opacity(0.18), lineWidth: 4)
                .frame(width: size, height: size)
            ArcSegment(progress: 0.20)
                .stroke(color, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .frame(width: size, height: size)
                .rotationEffect(.degrees(angle))
                .animation(.linear(duration: 0.016), value: angle)
        }
    }
}

struct ArcSegment: Shape {
    var progress: Double

    func path(in rect: CGRect) -> Path {
        let startAngle = -90.0
        let endAngle = startAngle + 360.0 * progress
        return Path { p in
            p.addArc(center: CGPoint(x: rect.midX, y: rect.midY),
                     radius: rect.width/2,
                     startAngle: .degrees(startAngle),
                     endAngle: .degrees(endAngle),
                     clockwise: false)
        }
    }
}

// Capsule with accent border, center divider, dark fill, accent text.
struct GoveePowerButtons: View {
    @ObservedObject var vm: GoveeDeviceViewModel

    var height: CGFloat = 38
    var borderColor: Color = .accentColor
    var fillColor: Color = Color(white: 0.08)

    var body: some View {
        HStack(spacing: 0) {
            Button("ON") { vm.setPower(.on) }
                .frame(maxWidth: .infinity, minHeight: height)
                .contentShape(Rectangle())

            Button("OFF") { vm.setPower(.off) }
                .frame(maxWidth: .infinity, minHeight: height)
                .contentShape(Rectangle())
        }
        .font(.headline)
        .foregroundColor(borderColor)
        .background(fillColor)
        .clipShape(Capsule())
        .overlay(
            Capsule().stroke(borderColor, lineWidth: 2)
        )
        .overlay(alignment: .center) {
            Rectangle()
                .fill(borderColor)
                .frame(width: 1)
                .padding(.vertical, 6)
        }
        .frame(width: 160)
        .buttonStyle(.plain)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Power")
    }
}

struct GoveeDeviceRow: View {
    let apiKey: String
    let device: SavedGoveeDevice
    @StateObject private var vm: GoveeDeviceViewModel

    init(apiKey: String, device: SavedGoveeDevice) {
        self.apiKey = apiKey
        self.device = device
        _vm = StateObject(wrappedValue: GoveeDeviceViewModel(apiKey: apiKey, device: device.device, model: device.model, deviceName: device.deviceName))
    }

    var body: some View {
        HStack {
            Text(device.displayName)
                .font(.headline)
            Spacer()
            GoveePowerButtons(vm: vm)
        }
        .onChange(of: apiKey) { newKey in
            vm.apiKey = newKey
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .cornerRadius(12)
        .overlay(
            Group {
                if let err = vm.errorMessage {
                    Text(err)
                        .foregroundColor(.red)
                        .font(.footnote)
                        .padding(.top, 40)
                }
            },
            alignment: .bottomLeading
        )
    }
}

// Row used previously to rename; now unused but kept if you prefer inline editing later.
struct SelectedDeviceEditRow: View {
    let device: SavedGoveeDevice
    let onRename: (String) -> Void

    @State private var nameText: String

    init(device: SavedGoveeDevice, onRename: @escaping (String) -> Void) {
        self.device = device
        self.onRename = onRename
        _nameText = State(initialValue: device.customName ?? "")
    }

    var body: some View {
        HStack {
            TextField(device.deviceName, text: $nameText)
                .textInputAutocapitalization(.words)
                .disableAutocorrection(true)
                .onChange(of: nameText) { newValue in
                    onRename(newValue)
                }

            Spacer()

            Text(device.model)
                .foregroundColor(.secondary)
        }
        .onChange(of: device.customName) { newValue in
            // keep local state in sync if model changes elsewhere
            nameText = newValue ?? ""
        }
    }
}

// Simple rename sheet used from Settings "Selected Devices"
struct RenameDeviceSheet: View {
    let device: SavedGoveeDevice
    @State var text: String
    let onSave: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField(device.deviceName, text: $text)
                        .textInputAutocapitalization(.words)
                        .disableAutocorrection(true)
                }
                Section {
                    Text("Leave blank to use the original device name.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("Rename")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") {
                        onSave(text)
                        dismiss()
                    }
                }
            }
        }
    }
}

// Snapshot of settings for unsaved-changes detection and restoration
private struct SettingsSnapshot: Equatable {
    var apiKey: String
    var tempLimit: Int
    var alertTempLimit: Int
    var driveRefreshSeconds: Int
    var serverURL: String
    var selectedDevices: [SavedGoveeDevice]

    init(from settings: SettingsViewModel) {
        self.apiKey = settings.apiKey
        self.tempLimit = settings.tempLimit
        self.alertTempLimit = settings.alertTempLimit
        self.driveRefreshSeconds = settings.driveRefreshSeconds
        self.serverURL = settings.serverURL
        self.selectedDevices = settings.selectedDevices
    }

    func apply(to settings: SettingsViewModel) {
        settings.apiKey = apiKey
        settings.tempLimit = tempLimit
        settings.alertTempLimit = alertTempLimit
        settings.driveRefreshSeconds = driveRefreshSeconds
        settings.serverURL = serverURL
        settings.selectedDevices = selectedDevices
    }
}

// MARK: - Settings UI

struct SettingsView: View {
    @ObservedObject var settings: SettingsViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var isFetching = false
    @State private var renamingDevice: SavedGoveeDevice? = nil

    // Unsaved-changes tracking
    @State private var initialSnapshot: SettingsSnapshot?
    @State private var showDiscardAlert = false

    private var hasUnsavedChanges: Bool {
        guard let snap = initialSnapshot else { return false }
        return snap.apiKey != settings.apiKey ||
               snap.tempLimit != settings.tempLimit ||
               snap.alertTempLimit != settings.alertTempLimit ||
               snap.driveRefreshSeconds != settings.driveRefreshSeconds ||
               snap.serverURL != settings.serverURL ||
               snap.selectedDevices != settings.selectedDevices
    }

    var body: some View {
        NavigationStack {
            List {
                // Server selection
                Section("Server") {
                    TextField("Server URL (e.g. example.com)", text: $settings.serverURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
#if os(iOS)
                        .keyboardType(.URL)
                        .textContentType(.URL)
#endif

                }

                // Either show API section (before fetch) or the discovered devices (after tap)
                if !settings.showDiscovery {
                    Section("Govee API") {
                        SecureField("API Key", text: $settings.apiKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
#if os(iOS)
                            .keyboardType(.asciiCapable)
#endif

                        Button {
                            Task {
                                settings.showDiscovery = true   // immediately swap UI
                                isFetching = true
                                await settings.fetchDevices()
                                isFetching = false
                            }
                        } label: {
                            if isFetching {
                                HStack {
                                    Spacer()
                                    ProgressView()
                                    Spacer()
                                }
                            } else {
                                Text("Fetch Devices")
                            }
                        }

                        if let err = settings.fetchError {
                            Text(err)
                                .foregroundColor(.red)
                                .font(.footnote)
                        }
                    }
                } else {
                    Section("Discovered Devices") {
                        if isFetching {
                            HStack {
                                Spacer()
                                ProgressView()
                                Spacer()
                            }
                        } else if settings.discoveredDevices.isEmpty {
                            Text("No devices found.")
                                .foregroundColor(.secondary)
                        } else {
                            ForEach(settings.discoveredDevices) { info in
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(info.deviceName)
                                        Text("\(info.model)")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    Toggle("", isOn: Binding(
                                        get: { settings.isSelected(info) },
                                        set: { settings.updateSelection(for: info, selected: $0) }
                                    ))
                                    .labelsHidden()
                                }
                            }
                        }

                        if let err = settings.fetchError {
                            Text(err)
                                .foregroundColor(.red)
                                .font(.footnote)
                        }
                    }
                }

                Section("Drive Temperature Limit") {
                    // Main limit: text field + stepper
                    HStack {
                        Text("Limit")
                        Spacer()
                        TextField("", value: $settings.tempLimit, format: .number)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 64)
#if os(iOS)
                            .keyboardType(.numberPad)
#endif
                        Stepper("", value: $settings.tempLimit, in: 0...120)
                            .labelsHidden()
                    }
                    .onChange(of: settings.tempLimit) { v in
                        settings.tempLimit = min(max(v, 0), 120)
                    }

                    // Alert threshold: text field + stepper
                    HStack {
                        Text("Alert at")
                        Spacer()
                        TextField("", value: $settings.alertTempLimit, format: .number)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 64)
#if os(iOS)
                            .keyboardType(.numberPad)
#endif
                        Stepper("", value: $settings.alertTempLimit, in: 0...120)
                            .labelsHidden()
                    }
                    .onChange(of: settings.alertTempLimit) { v in
                        settings.alertTempLimit = min(max(v, 0), 120)
                    }
                }

                Section("Drive Refresh Rate") {
                    HStack {
                        Text("Refresh every")
                        Spacer()
                        TextField("", value: $settings.driveRefreshSeconds, format: .number)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 64)
#if os(iOS)
                            .keyboardType(.numberPad)
#endif
                        Stepper("", value: $settings.driveRefreshSeconds, in: 2...600)
                            .labelsHidden()
                    }
                    .onChange(of: settings.driveRefreshSeconds) { v in
                        settings.driveRefreshSeconds = min(max(v, 2), 600)
                    }
                }

                // Selected devices with reorder + tap to rename
                Section("Selected Devices") {
                    if settings.selectedDevices.isEmpty {
                        Text("No devices selected.")
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(settings.selectedDevices) { dev in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(dev.displayName)
                                    Text(dev.model)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                renamingDevice = dev
                            }
                        }
                        .onMove(perform: settings.moveSelectedDevices)

                        Text("Tap Edit to reorder. Tap a row to rename.")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .navigationTitle("Settings")
            .onAppear {
                // Capture initial snapshot for unsaved-changes detection
                if initialSnapshot == nil {
                    initialSnapshot = SettingsSnapshot(from: settings)
                }
            }
            .onDisappear {
                // Clear discovery state when closing settings
                settings.clearDiscovery()
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close") {
                        if hasUnsavedChanges {
                            showDiscardAlert = true
                        } else {
                            dismiss()
                        }
                    }
                }
                // Add Edit button for reordering
                ToolbarItem(placement: .topBarTrailing) {
                    EditButton()
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") {
                        settings.save()
                        // Update snapshot to the saved state and close
                        initialSnapshot = SettingsSnapshot(from: settings)
                        dismiss()
                    }
                }
            }
            .sheet(item: $renamingDevice) { dev in
                RenameDeviceSheet(
                    device: dev,
                    text: dev.customName ?? "",
                    onSave: { newName in
                        settings.setCustomName(for: dev.id, to: newName)
                    }
                )
            }
            .alert("Discard changes?", isPresented: $showDiscardAlert) {
                Button("Discard Changes", role: .destructive) {
                    if let snap = initialSnapshot {
                        snap.apply(to: settings)
                    }
                    dismiss()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("You have unsaved changes. Closing will discard them.")
            }
        }
    }
}

// MARK: - Main Content

struct ContentView: View {
    @StateObject private var driveVM = DriveViewModel()
    @StateObject private var settingsVM = SettingsViewModel()

    @State private var showSettings = false
    @State private var alertArmed = true // to avoid spamming notifications

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {

                    // Govee Devices (selected)
                    if settingsVM.selectedDevices.isEmpty {
                        HStack {
                            Image(systemName: "lightbulb")
                                .foregroundColor(.accentColor)
                            Text("No Govee devices on the main page. Add some in Settings.")
                                .foregroundColor(.secondary)
                            Spacer()
                        }
                        .padding()
                        .background(Color(.secondarySystemBackground))
                        .cornerRadius(12)
                    } else {
                        VStack(spacing: 12) {
                            ForEach(settingsVM.selectedDevices) { dev in
                                GoveeDeviceRow(apiKey: settingsVM.apiKey, device: dev)
                            }
                        }
                    }

                    Spacer(minLength: 12)
                }
                .padding()
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                }
            }
            .sheet(isPresented: $showSettings, onDismiss: {
                // Re-arm alert and clear discovery when settings closes
                alertArmed = true
                settingsVM.clearDiscovery()
            }) {
                SettingsView(settings: settingsVM)
            }
            .task {
                NotificationManager.shared.requestAuthorization()
                // Apply server from settings and start polling only if set
                driveVM.serverURLString = settingsVM.serverURL
                if !settingsVM.serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    driveVM.startPolling(every: TimeInterval(settingsVM.driveRefreshSeconds))
                }
            }
            .onChange(of: settingsVM.serverURL) { newValue in
                // Update server and restart polling when changed
                driveVM.serverURLString = newValue
                driveVM.stopPolling()
                if !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    driveVM.startPolling(every: TimeInterval(settingsVM.driveRefreshSeconds))
                }
            }
            .onChange(of: settingsVM.driveRefreshSeconds) { newValue in
                if !settingsVM.serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    driveVM.startPolling(every: TimeInterval(newValue))
                }
            }
            .onChange(of: settingsVM.alertTempLimit) { _ in
                // Re-arm when the alert threshold changes
                alertArmed = true
            }
            // Drive data updates
            .onReceive(driveVM.$data) { newData in
                guard let d = newData else { return }
                let maxTemp = max(d.drive1Temp, d.drive2Temp)
                if maxTemp >= settingsVM.alertTempLimit {
                    if alertArmed {
                        NotificationManager.shared.sendDriveAlert(maxTemp: maxTemp, limit: settingsVM.alertTempLimit)
                        alertArmed = false
                    }
                } else {
                    // Re-arm once temps fall back below the alert threshold
                    alertArmed = true
                }
            }
            // Top status bar: Drive info with optional Fan Speed on the right
            .safeAreaInset(edge: .top) {
                VStack {
                    VStack(alignment: .leading, spacing: 10) {
                        // If no server is configured, show guidance instead of "Loading…"
                        if settingsVM.serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text("Select a server in Settings")
                                .font(.headline)
                                .foregroundColor(.secondary)
                        } else if let d = driveVM.data, !driveVM.hasError {
                            HStack(alignment: .top) {
                                // Drive 1 column
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Drive 1")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                    Text("Temp: \(d.drive1Temp)°C")
                                        .font(.headline)
                                        .foregroundColor(d.drive1Temp >= settingsVM.tempLimit ? .red : .primary)
                                    Text("Count: \(d.drive1Count)")
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                }

                                Spacer(minLength: 16)

                                // Drive 2 column (shifted slightly left to make room for the fan column)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Drive 2")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                    Text("Temp: \(d.drive2Temp)°C")
                                        .font(.headline)
                                        .foregroundColor(d.drive2Temp >= settingsVM.tempLimit ? .red : .primary)
                                    Text("Count: \(d.drive2Count)")
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                }

                                // Fan speed column at the far right (only if provided)
                                if let fan = d.fanSpeed {
                                    Spacer(minLength: 16)
                                    VStack(alignment: .trailing, spacing: 4) {
                                        Text("Fan")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                        Text("\(fan)%")
                                            .font(.headline)
                                            .foregroundColor(.primary)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .trailing)
                                }
                            }
                        } else if driveVM.hasError {
                            Text("Can't connect to server")
                                .foregroundColor(.red)
                                .font(.callout.bold())
                                .frame(height: 22, alignment: .leading)
                                .padding(.top, 2)
                        } else {
                            Text("Loading…")
                                .font(.headline)
                        }
                    }
                    .padding()
                    .background(Color(.secondarySystemBackground))
                    .cornerRadius(12)
                }
                .padding(.horizontal)
                .padding(.top, 8)
            }
            // Bottom status bar: left indicator, center "Last updated", right small refresh
            .safeAreaInset(edge: .bottom) {
                HStack {
                    // Left: indicator (smaller, subdued)
                    if driveVM.hasError {
                        RotatingIndicator(
                            color: .red,
                            angle: driveVM.spinnerAngle,
                            size: 16
                        )
                    } else {
                        ProgressIndicator(
                            progress: driveVM.interval == 0 ? 1 : driveVM.timeUntilNextFetch / driveVM.interval,
                            color: .secondary,
                            size: 16
                        )
                    }

                    Spacer()

                    // Center: last updated / retrying / loading (less noticeable)
                    Group {
                        if settingsVM.serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text("Select a server in Settings")
                        } else if driveVM.hasError {
                            Text("Retrying in \(Int(ceil(driveVM.retrySecondsLeft)))s")
                        } else if let ts = driveVM.data?.timestamp {
                            Text("Last updated: \(ts)")
                        } else {
                            Text("Loading…")
                        }
                    }
                    .font(.footnote.monospacedDigit())
                    .foregroundColor(.secondary)

                    Spacer()

                    // Right: small, subtle reload button
                    Button {
                        driveVM.manualRefresh()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 14, weight: .regular))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Manual Refresh")
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                .background(Color(.secondarySystemBackground))
            }
            .onDisappear {
                driveVM.stopPolling()
            }
        }
    }
}
