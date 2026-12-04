import CoreLocation
import SwiftUI

/// Weather from Open-Meteo (free, no key), for this Mac's location or a city typed in Settings. Refreshed every 30 min.
@Observable
final class WeatherService: NSObject, CLLocationManagerDelegate {
    struct Now: Equatable {
        var temp: Int, code: Int, day: Bool
        var high: Int, low: Int, rain: Int     // today; rain = max precipitation chance %
        var tomorrowHigh: Int, tomorrowLow: Int, tomorrowCode: Int
        var place: String
        var hours: [Hour] = []  // from this hour on, next 24 h
        var days: [Day] = []    // today + 6
    }
    struct Hour: Equatable, Identifiable { var label: String, temp: Int, code: Int, day: Bool; var id: String { label } }
    struct Day: Equatable, Identifiable { var label: String, high: Int, low: Int, code: Int, rain: Int, date = ""; var id: String { label } } // date: "2026-11-27"
    var now: Now?
    var status = ""  // why there's no weather, for Settings

    @ObservationIgnored private let location = CLLocationManager()
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var lastCity = ""
    @ObservationIgnored private var lastWing = false

    override init() {
        super.init()
        location.delegate = self
        location.desiredAccuracy = kCLLocationAccuracyKilometer
        timer = Timer.scheduledTimer(withTimeInterval: 1800, repeats: true) { [weak self] _ in self?.refresh() }
        NotificationCenter.default.addObserver(forName: Prefs.changed, object: nil, queue: .main) { [weak self] _ in
            guard let self, Prefs.shared.weatherCity != lastCity || Prefs.shared.weatherWing != lastWing else { return }
            refresh()
        }
        refresh()
    }

    var unit: String { Locale.current.measurementSystem == .us ? "fahrenheit" : "celsius" }

    func refresh() {
        let city = Prefs.shared.weatherCity.trimmingCharacters(in: .whitespaces)
        lastCity = Prefs.shared.weatherCity
        lastWing = Prefs.shared.weatherWing
        if city.isEmpty {
            switch location.authorizationStatus {
            case .notDetermined: location.requestWhenInUseAuthorization()
            case .denied, .restricted: status = "Location is off for Dynisland. Type a city instead."
            default: location.requestLocation()
            }
        } else {
            Task { await geocode(city) }
        }
    }

    func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        if Prefs.shared.weatherCity.isEmpty, m.authorizationStatus == .authorized || m.authorizationStatus == .authorizedAlways { m.requestLocation() }
        else if m.authorizationStatus == .denied { status = "Location is off for Dynisland. Type a city instead." }
    }
    func locationManager(_ m: CLLocationManager, didUpdateLocations l: [CLLocation]) {
        guard let c = l.last?.coordinate else { return }
        Task { await load(lat: c.latitude, lon: c.longitude, place: "") }
    }
    func locationManager(_ m: CLLocationManager, didFailWithError error: Error) { status = "Couldn't find your location." }

    private func geocode(_ city: String) async {
        var q = URLComponents(string: "https://geocoding-api.open-meteo.com/v1/search")!
        q.queryItems = [.init(name: "name", value: city), .init(name: "count", value: "1")]
        guard let root = await json(q.url!), let r = (root["results"] as? [[String: Any]])?.first,
              let lat = r["latitude"] as? Double, let lon = r["longitude"] as? Double else {
            await MainActor.run { status = "No place called \"\(city)\"." }
            return
        }
        await load(lat: lat, lon: lon, place: r["name"] as? String ?? city)
    }

    private func load(lat: Double, lon: Double, place: String) async {
        var q = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        q.queryItems = [.init(name: "latitude", value: String(format: "%.2f", lat)), .init(name: "longitude", value: String(format: "%.2f", lon)),
                        .init(name: "current", value: "temperature_2m,weather_code,is_day"),
                        .init(name: "hourly", value: "temperature_2m,weather_code,is_day"),
                        .init(name: "daily", value: "temperature_2m_max,temperature_2m_min,weather_code,precipitation_probability_max"),
                        .init(name: "timezone", value: "auto"), .init(name: "forecast_days", value: "7"),
                        .init(name: "temperature_unit", value: unit)]
        guard let root = await json(q.url!), let cur = root["current"] as? [String: Any], let daily = root["daily"] as? [String: Any] else {
            await MainActor.run { status = "Couldn't load the weather." }
            return
        }
        func ints(_ k: String) -> [Int] { (daily[k] as? [Any] ?? []).map { Int((($0 as? NSNumber)?.doubleValue ?? 0).rounded()) } }
        let hi = ints("temperature_2m_max"), lo = ints("temperature_2m_min"), codes = ints("weather_code"), rain = ints("precipitation_probability_max")
        guard hi.count >= 2, lo.count >= 2, codes.count >= 2 else { return }
        var n = Now(temp: Int((cur["temperature_2m"] as? Double ?? 0).rounded()), code: cur["weather_code"] as? Int ?? 0, day: (cur["is_day"] as? Int ?? 1) == 1,
                    high: hi[0], low: lo[0], rain: rain.first ?? 0, tomorrowHigh: hi[1], tomorrowLow: lo[1], tomorrowCode: codes[1], place: place)
        // Times arrive in the place's own time zone ("2026-11-26T14:00"); labels are shown in that zone too, like Weather.
        let zone = TimeZone(secondsFromGMT: root["utc_offset_seconds"] as? Int ?? 0) ?? .current
        let parse = DateFormatter(), hourLabel = DateFormatter(), dayLabel = DateFormatter()
        for f in [parse, hourLabel, dayLabel] { f.timeZone = zone }
        parse.locale = Locale(identifier: "en_US_POSIX")
        hourLabel.setLocalizedDateFormatFromTemplate("j")
        dayLabel.setLocalizedDateFormatFromTemplate("EEE")
        if let hourly = root["hourly"] as? [String: Any], let times = hourly["time"] as? [String] {
            func col(_ k: String) -> [Int] { (hourly[k] as? [Any] ?? []).map { Int((($0 as? NSNumber)?.doubleValue ?? 0).rounded()) } }
            let temps = col("temperature_2m"), hcodes = col("weather_code"), isDay = col("is_day")
            let nowHour = String((cur["time"] as? String ?? "").prefix(13)) // "2026-11-26T14"
            parse.dateFormat = "yyyy-MM-dd'T'HH:mm"
            if let start = times.firstIndex(where: { $0.hasPrefix(nowHour) }) {
                n.hours = (start..<min(start + 24, times.count, temps.count, hcodes.count)).map { i in
                    Hour(label: i == start ? "Now" : parse.date(from: times[i]).map(hourLabel.string) ?? "", temp: temps[i], code: hcodes[i],
                         day: (isDay.indices.contains(i) ? isDay[i] : 1) == 1)
                }
            }
        }
        if let dates = daily["time"] as? [String] {
            parse.dateFormat = "yyyy-MM-dd"
            n.days = (0..<min(dates.count, hi.count, lo.count, codes.count)).map { i in
                Day(label: i == 0 ? "Today" : parse.date(from: dates[i]).map(dayLabel.string) ?? "", high: hi[i], low: lo[i], code: codes[i],
                    rain: rain.indices.contains(i) ? rain[i] : 0, date: dates[i])
            }
        }
        let result = n
        await MainActor.run { now = result; status = "" }
    }

    private func json(_ url: URL) async -> [String: Any]? {
        guard let (data, _) = try? await URLSession.shared.data(from: url) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// SF Symbol for a WMO weather code.
    static func symbol(_ code: Int, day: Bool = true) -> String {
        switch code {
        case 0: day ? "sun.max.fill" : "moon.stars.fill"
        case 1, 2: day ? "cloud.sun.fill" : "cloud.moon.fill"
        case 3: "cloud.fill"
        case 45, 48: "cloud.fog.fill"
        case 51...57: "cloud.drizzle.fill"
        case 61...67, 80...82: "cloud.rain.fill"
        case 71...77, 85, 86: "cloud.snow.fill"
        case 95...99: "cloud.bolt.rain.fill"
        default: "cloud.fill"
        }
    }

    static func condition(_ code: Int) -> String {
        switch code {
        case 0: "Clear"
        case 1: "Mostly clear"
        case 2: "Partly cloudy"
        case 3: "Cloudy"
        case 45, 48: "Fog"
        case 51...57: "Drizzle"
        case 61...67, 80...82: "Rain"
        case 71...77, 85, 86: "Snow"
        case 95...99: "Thunderstorm"
        default: "—"
        }
    }
}

/// Island page: current conditions on the left, the next hours and the week on the right, like the Weather app.
struct WeatherSection: View {
    let weather: WeatherService

    var body: some View {
        if let w = weather.now {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Label(w.place.isEmpty ? "My Location" : w.place, systemImage: w.place.isEmpty ? "location.fill" : "mappin")
                        .font(.system(size: 11, weight: .semibold)).lineLimit(1).labelStyle(.titleAndIcon)
                    HStack(alignment: .center, spacing: 0) {
                        Text("\(w.temp)°").font(.system(size: 38, weight: .light).monospacedDigit()).lineLimit(1).minimumScaleFactor(0.6)
                        Spacer(minLength: 2)
                        WeatherScene(code: w.code, day: w.day).frame(width: 44, height: 44)
                    }
                    Text(WeatherService.condition(w.code)).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
                    Text("H:\(w.high)°  L:\(w.low)°").font(.system(size: 11, weight: .medium).monospacedDigit()).foregroundStyle(.secondary)
                }
                .padding(12)
                .frame(width: 128, alignment: .leading)
                .frame(maxHeight: .infinity)
                .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                VStack(spacing: 0) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 0) {
                            ForEach(w.hours) { h in
                                cell(h.label, WeatherService.symbol(h.code, day: h.day), "\(h.temp)°", bold: h.label == "Now")
                            }
                        }
                    }
                    Divider().overlay(.white.opacity(0.1)).padding(.horizontal, 8)
                    HStack(spacing: 0) {
                        ForEach(w.days) { d in
                            cell(d.label, WeatherService.symbol(d.code), "\(d.high)° \(d.low)°", bold: d.label == "Today", rain: d.rain)
                                .frame(maxWidth: .infinity)
                        }
                    }
                }
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        } else {
            Placeholder(icon: "cloud.sun", text: weather.status.isEmpty ? "Loading the weather…" : weather.status)
                .task { weather.refresh() }
        }
    }

    private func cell(_ top: String, _ symbol: String, _ bottom: String, bold: Bool, rain: Int = 0) -> some View {
        VStack(spacing: 2) {
            Text(top).font(.system(size: 9, weight: bold ? .bold : .medium)).foregroundStyle(bold ? .primary : .secondary).lineLimit(1)
            Image(systemName: symbol).symbolRenderingMode(.multicolor).font(.system(size: 13)).frame(height: 16)
                .overlay(alignment: .bottom) {
                    if rain >= 30 { Text("\(rain)%").font(.system(size: 7, weight: .bold)).foregroundStyle(.cyan).offset(y: 9) }
                }
            Text(bottom).font(.system(size: 10, weight: .semibold).monospacedDigit()).lineLimit(1).padding(.top, rain >= 30 ? 4 : 0)
        }
        .frame(minWidth: 38)
        .padding(.vertical, 2)
    }
}

/// Today's (or tomorrow's) weather beside a Calendar day title.
struct WeatherBadge: View {
    let code: Int
    var day = true
    let text: String
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: WeatherService.symbol(code, day: day)).symbolRenderingMode(.multicolor)
            Text(text).monospacedDigit()
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
}

/// The current weather as a small looping animation: the sun turns and glows, clouds drift, rain and snow fall,
/// lightning flashes, stars twinkle at night. Still when Reduce Motion is on.
struct WeatherScene: View {
    let code: Int
    let day: Bool
    @Environment(\.accessibilityReduceMotion) private var still

    private enum Kind { case clear, partly, cloudy, fog, drizzle, rain, snow, storm }
    private var kind: Kind {
        switch code {
        case 0: .clear
        case 1, 2: .partly
        case 45, 48: .fog
        case 51...57: .drizzle
        case 61...67, 80...82: .rain
        case 71...77, 85, 86: .snow
        case 95...99: .storm
        default: .cloudy
        }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: still)) { ctx in
            let t = still ? 0 : ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3600)
            ZStack {
                switch kind {
                case .clear: day ? AnyView(sun(t, size: 30)) : AnyView(moon(t, size: 26))
                case .partly:
                    (day ? AnyView(sun(t, size: 22)) : AnyView(moon(t, size: 19))).offset(x: -7, y: -7)
                    cloud(t, size: 26, phase: 0).offset(x: 4, y: 6)
                case .cloudy:
                    cloud(t, size: 22, phase: 1.6, shade: 0.6).offset(x: 8, y: -6)
                    cloud(t, size: 28, phase: 0).offset(x: -3, y: 5)
                case .fog:
                    cloud(t, size: 26, phase: 0).offset(y: -6)
                    fog(t)
                case .drizzle: fall(t, count: 4, speed: 0.9, snow: false); cloud(t, size: 28, phase: 0).offset(y: -8)
                case .rain: fall(t, count: 6, speed: 1.4, snow: false); cloud(t, size: 28, phase: 0, shade: 0.8).offset(y: -8)
                case .snow: fall(t, count: 6, speed: 0.45, snow: true); cloud(t, size: 28, phase: 0).offset(y: -8)
                case .storm:
                    fall(t, count: 5, speed: 1.5, snow: false)
                    bolt(t)
                    cloud(t, size: 28, phase: 0, shade: 0.55).offset(y: -8)
                }
            }
            .frame(width: 44, height: 44)
        }
        .allowsHitTesting(false)
    }

    private func sun(_ t: Double, size: CGFloat) -> some View {
        Image(systemName: "sun.max.fill").font(.system(size: size))
            .foregroundStyle(.yellow)
            .rotationEffect(.degrees(t * 18))
            .scaleEffect(1 + 0.05 * sin(t * 2))
            .shadow(color: .orange.opacity(0.55 + 0.25 * sin(t * 2)), radius: 6 + 3 * sin(t * 2))
    }

    private func moon(_ t: Double, size: CGFloat) -> some View {
        ZStack {
            Image(systemName: "moon.fill").font(.system(size: size)).foregroundStyle(Color(white: 0.95))
                .shadow(color: .white.opacity(0.4), radius: 5)
                .offset(y: 1.5 * sin(t * 1.2))
            ForEach(0..<3, id: \.self) { i in // twinkling stars, each on its own beat
                let spot = [CGPoint(x: 15, y: -13), CGPoint(x: -15, y: -9), CGPoint(x: 13, y: 12)][i]
                Image(systemName: "sparkle").font(.system(size: [8, 6, 5][i])).foregroundStyle(.white)
                    .opacity(0.35 + 0.65 * max(0, sin(t * 2.2 + Double(i) * 2.1)))
                    .offset(x: spot.x, y: spot.y)
            }
        }
    }

    private func cloud(_ t: Double, size: CGFloat, phase: Double, shade: Double = 1) -> some View {
        Image(systemName: "cloud.fill").font(.system(size: size))
            .foregroundStyle(Color(white: shade))
            .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
            .offset(x: 2.5 * sin(t * 0.7 + phase))
    }

    /// Drops (or flakes) falling from under the cloud, spread across it and staggered in time.
    private func fall(_ t: Double, count: Int, speed: Double, snow: Bool) -> some View {
        ZStack {
            ForEach(0..<count, id: \.self) { i in
                let p = (t * speed + Double(i) * 0.618).truncatingRemainder(dividingBy: 1) // 0 → 1 down the fall; golden-ratio starts so drops don't line up
                let x = -12 + 24 * Double(i) / Double(max(1, count - 1)) + (snow ? 2.5 * sin(t * 2 + Double(i)) : -3 * p)
                Group {
                    if snow { Circle().fill(.white).frame(width: 3.5, height: 3.5) }
                    else { Capsule().fill(Color(red: 0.55, green: 0.8, blue: 1)).frame(width: 2, height: 7) }
                }
                .opacity(p < 0.15 ? p / 0.15 : 1 - (p - 0.15) / 0.85)
                .offset(x: x, y: 2 + 18 * p)
            }
        }
    }

    private func fog(_ t: Double) -> some View {
        VStack(spacing: 4) {
            ForEach(0..<3, id: \.self) { i in
                Capsule().fill(.white.opacity(0.55)).frame(width: 26 - CGFloat(i) * 4, height: 2.5)
                    .offset(x: 5 * sin(t * 0.9 + Double(i) * 1.3))
            }
        }
        .offset(y: 12)
    }

    /// A double flash about every three seconds.
    private func bolt(_ t: Double) -> some View {
        let f = t.truncatingRemainder(dividingBy: 3)
        let on = f < 0.12 || (f > 0.22 && f < 0.3)
        return Image(systemName: "bolt.fill").font(.system(size: 16)).foregroundStyle(.yellow)
            .shadow(color: .yellow, radius: on ? 6 : 0)
            .opacity(on ? 1 : 0)
            .offset(x: 2, y: 10)
    }
}
