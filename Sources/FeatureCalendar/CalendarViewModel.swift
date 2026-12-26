import FDBCore
import Foundation

public enum CalendarSectionMode: String, Sendable, CaseIterable, Hashable {
    case events
    case freeBusy

    public var title: String {
        switch self {
        case .events: return "日程"
        case .freeBusy: return "忙闲与空闲时段"
        }
    }
}

public enum CalendarRangePreset: Int, Sendable, CaseIterable, Hashable {
    case today = 1
    case week = 7
    case twoWeeks = 14

    public var title: String {
        switch self {
        case .today: return "今天"
        case .week: return "未来 7 天"
        case .twoWeeks: return "未来 14 天"
        }
    }
}

@Observable
@MainActor
public final class CalendarViewModel {
    public var sectionMode: CalendarSectionMode = .events
    public var rangePreset: CalendarRangePreset = .week
    public var calendars: [WorkspaceCalendarSummary] = []
    public var selectedCalendarID: String?
    public var events: [CalendarEventItem] = []
    public var selectedEvent: CalendarEventItem?
    public var freeBusy: CalendarFreeBusyResult?
    public var availableSlots: [CalendarAvailableSlot] = []
    public var slotDurationMinutes: Int = 30
    public var isPluginUnavailable: Bool = false

    // Quick create event sheet
    public var isCreateSheetPresented: Bool = false
    public var draftTitle: String = ""
    public var draftLocation: String = ""
    public var draftDescription: String = ""
    public var draftStartDate: Date = CalendarViewModel.defaultNextHourDate()
    public var draftDurationMinutes: Int = 60
    public var draftIsAllDay: Bool = false
    public var isCreatingEvent: Bool = false
    public var createError: HumanError?

    public var isLoading: Bool = false
    public var isLoadingFreeBusy: Bool = false
    public var error: HumanError?

    private let endpoint: ServerEndpoint
    private let apiClient: any FDBAPIClientProtocol
    private let timeZoneIdentifier: String
    private let referenceDateProvider: @Sendable () -> Date
    private let onOpenDeepLink: (@MainActor (String) -> Void)?
    private let onOpenExternalURL: (@MainActor (String) -> Void)?
    private let onSessionExpired: (@MainActor () -> Void)?

    public init(
        endpoint: ServerEndpoint,
        apiClient: any FDBAPIClientProtocol,
        timeZoneIdentifier: String = TimeZone.current.identifier,
        referenceDateProvider: @escaping @Sendable () -> Date = { Date() },
        onOpenDeepLink: (@MainActor (String) -> Void)? = nil,
        onOpenExternalURL: (@MainActor (String) -> Void)? = nil,
        onSessionExpired: (@MainActor () -> Void)? = nil
    ) {
        self.endpoint = endpoint
        self.apiClient = apiClient
        self.timeZoneIdentifier = timeZoneIdentifier
        self.referenceDateProvider = referenceDateProvider
        self.onOpenDeepLink = onOpenDeepLink
        self.onOpenExternalURL = onOpenExternalURL
        self.onSessionExpired = onSessionExpired
    }

    public var writableCalendars: [WorkspaceCalendarSummary] {
        calendars.filter { !$0.isReadOnly }
    }

    public func load(initialEventID: String? = nil) async {
        isLoading = true
        isPluginUnavailable = false
        error = nil

        let (windowStart, windowEnd) = currentWindowBounds()
        let currentEndpoint = endpoint
        let client = apiClient
        let tz = timeZoneIdentifier
        let calID = selectedCalendarID

        async let calendarsTask: Result<[WorkspaceCalendarSummary], any Error> = {
            do {
                return .success(try await client.listCalendars(endpoint: currentEndpoint, spaceSlug: nil))
            } catch {
                return .failure(error)
            }
        }()

        async let eventsTask: Result<[CalendarEventItem], any Error> = {
            do {
                return .success(
                    try await client.listCalendarEvents(
                        endpoint: currentEndpoint,
                        start: windowStart,
                        end: windowEnd,
                        timezone: tz,
                        calendarID: calID,
                        spaceSlug: nil,
                        query: nil,
                        limit: 100
                    )
                )
            } catch {
                return .failure(error)
            }
        }()

        let calResult = await calendarsTask
        let evResult = await eventsTask

        switch (calResult, evResult) {
        case let (.success(fetchedCalendars), .success(fetchedEvents)):
            calendars = fetchedCalendars
            events = fetchedEvents.sorted { $0.startUTC < $1.startUTC }
            isLoading = false
            isPluginUnavailable = false
            error = nil
            if let targetID = ResilientDecode.nonBlank(initialEventID) {
                selectedEvent = events.first { $0.eventID == targetID || $0.id == targetID }
            }
            if sectionMode == .freeBusy {
                await loadFreeBusy()
            }

        case let (.failure(err), _), let (_, .failure(err)):
            handleFailure(err)
            isLoading = false
        }
    }

    public func selectRange(_ preset: CalendarRangePreset) async {
        rangePreset = preset
        await load()
    }

    public func selectCalendar(id: String?) async {
        selectedCalendarID = id
        await load()
    }

    public func switchSection(_ mode: CalendarSectionMode) async {
        sectionMode = mode
        if mode == .freeBusy && freeBusy == nil && !isPluginUnavailable {
            await loadFreeBusy()
        }
    }

    public func loadFreeBusy() async {
        isLoadingFreeBusy = true
        error = nil

        let (windowStart, windowEnd) = currentWindowBounds()
        let targetIDs: [String]
        if let selected = selectedCalendarID {
            targetIDs = [selected]
        } else {
            targetIDs = calendars.map(\.id)
        }

        let currentEndpoint = endpoint
        let client = apiClient
        let tz = timeZoneIdentifier
        let duration = slotDurationMinutes

        async let fbTask: Result<CalendarFreeBusyResult, any Error> = {
            do {
                return .success(
                    try await client.fetchCalendarFreeBusy(
                        endpoint: currentEndpoint,
                        request: CalendarFreeBusyRequest(
                            calendarIDs: targetIDs,
                            start: windowStart,
                            end: windowEnd,
                            timezone: tz
                        )
                    )
                )
            } catch {
                return .failure(error)
            }
        }()

        async let slotsTask: CalendarFindSlotsResult? = {
            try? await client.findCalendarSlots(
                endpoint: currentEndpoint,
                request: CalendarFindSlotsRequest(
                    calendarIDs: targetIDs,
                    start: windowStart,
                    end: windowEnd,
                    durationMinutes: duration,
                    timezone: tz,
                    maxResults: 8
                )
            )
        }()

        let fbResult = await fbTask
        let slotsResult = await slotsTask

        switch fbResult {
        case let .success(result):
            freeBusy = result
            availableSlots = slotsResult?.slots ?? []
            isLoadingFreeBusy = false
            isPluginUnavailable = false
            error = nil
        case let .failure(err):
            handleFailure(err)
            isLoadingFreeBusy = false
        }
    }

    public func presentCreateEventSheet() {
        draftTitle = ""
        draftLocation = ""
        draftDescription = ""
        draftStartDate = Self.defaultNextHourDate(from: referenceDateProvider())
        draftDurationMinutes = 60
        draftIsAllDay = false
        createError = nil
        isCreateSheetPresented = true
    }

    public func createEvent() async {
        guard !isCreatingEvent else { return }
        let title = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            createError = HumanError(
                title: "请填写日程标题",
                message: "标题不能为空。",
                recoveryAction: .fixInput,
                diagnostic: "calendar_create_empty_title"
            )
            return
        }

        let targetCalendarID = selectedCalendarID
            ?? writableCalendars.first?.id
            ?? calendars.first?.id
        guard let calendarID = targetCalendarID, !calendarID.isEmpty else {
            createError = HumanError(
                title: "未找到可用日历",
                message: "当前工作区尚未配置可写入的日历。",
                recoveryAction: .contactAdmin,
                diagnostic: "calendar_create_missing_calendar"
            )
            return
        }

        isCreatingEvent = true
        createError = nil

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let startStr = formatter.string(from: draftStartDate)
        let endDate = draftStartDate.addingTimeInterval(TimeInterval(max(15, draftDurationMinutes) * 60))
        let endStr = formatter.string(from: endDate)

        do {
            let created = try await apiClient.createCalendarEvent(
                endpoint: endpoint,
                request: CreateCalendarEventRequest(
                    calendarID: calendarID,
                    title: title,
                    description: ResilientDecode.nonBlank(draftDescription),
                    location: ResilientDecode.nonBlank(draftLocation),
                    start: startStr,
                    end: endStr,
                    startTZ: timeZoneIdentifier,
                    endTZ: timeZoneIdentifier,
                    isAllDay: draftIsAllDay
                )
            )
            events.append(created)
            events.sort { $0.startUTC < $1.startUTC }
            isCreatingEvent = false
            isCreateSheetPresented = false
        } catch {
            let presented = HumanError.present(anyError: error)
            isCreatingEvent = false
            createError = presented
            if presented.recoveryAction == .signInAgain {
                onSessionExpired?()
            }
        }
    }

    public func openDeepLink(_ uri: String) {
        onOpenDeepLink?(uri)
    }

    public func openExternalURL(_ url: String) {
        onOpenExternalURL?(url)
    }

    public func clearError() {
        error = nil
    }

    public func formatEventWindow(_ event: CalendarEventItem) -> String {
        if event.isAllDay {
            if let date = ResilientDecode.nonBlank(event.startDate) {
                return "\(date) · 全天"
            }
            return "全天"
        }
        guard let start = HumanFormat.parseISO8601(event.startUTC) else {
            return event.startLocal ?? event.startUTC
        }
        let tz = TimeZone(identifier: timeZoneIdentifier) ?? .current
        let startLabel = HumanFormat.shortDateTime(start, locale: .zh, timeZone: tz)
        if let end = HumanFormat.parseISO8601(event.endUTC) {
            let timeOnly = DateFormatter()
            timeOnly.timeZone = tz
            timeOnly.locale = Locale(identifier: "zh_CN")
            timeOnly.dateFormat = "HH:mm"
            return "\(startLabel)–\(timeOnly.string(from: end))"
        }
        return startLabel
    }

    public func formatBusyWindow(_ interval: CalendarBusyInterval) -> String {
        guard let start = HumanFormat.parseISO8601(interval.startUTC) else {
            return interval.startUTC
        }
        let tz = TimeZone(identifier: timeZoneIdentifier) ?? .current
        let startLabel = HumanFormat.shortDateTime(start, locale: .zh, timeZone: tz)
        if let end = HumanFormat.parseISO8601(interval.endUTC) {
            let timeOnly = DateFormatter()
            timeOnly.timeZone = tz
            timeOnly.locale = Locale(identifier: "zh_CN")
            timeOnly.dateFormat = "HH:mm"
            return "\(startLabel)–\(timeOnly.string(from: end))"
        }
        return startLabel
    }

    public static func statusLabel(_ rawStatus: String) -> String {
        switch rawStatus.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "tentative": return "待定"
        case "cancelled": return "已取消"
        default: return "已确认"
        }
    }

    // MARK: - Private Helpers

    private func currentWindowBounds() -> (String, String) {
        let now = referenceDateProvider()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZoneIdentifier) ?? .current
        let startOfDay = calendar.startOfDay(for: now)
        let endDate = calendar.date(byAdding: .day, value: rangePreset.rawValue, to: startOfDay)
            ?? startOfDay.addingTimeInterval(TimeInterval(rangePreset.rawValue * 86_400))
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return (formatter.string(from: startOfDay), formatter.string(from: endDate))
    }

    private func handleFailure(_ err: any Error) {
        if let appError = err as? FDBAppError, case .pluginUnavailable = appError {
            isPluginUnavailable = true
            error = nil
            return
        }
        let presented = HumanError.present(anyError: err)
        error = presented
        if presented.recoveryAction == .signInAgain {
            onSessionExpired?()
        }
    }

    private static func defaultNextHourDate(from date: Date = Date()) -> Date {
        let interval = ceil(date.timeIntervalSinceReferenceDate / 3600.0) * 3600.0
        return Date(timeIntervalSinceReferenceDate: interval)
    }
}
