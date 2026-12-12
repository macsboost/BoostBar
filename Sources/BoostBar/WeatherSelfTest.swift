import Foundation

/// `BoostBar --weather-selftest` checks the weather gauge's logic without a Mac's menu bar: the unit maths, the
/// parsers (against sample replies from each service and station), the tile arithmetic and the priority ladder with
/// its hold timers. Add `--live` to also fetch a real forecast, the alerts and a radar tile and print what came back
/// (network trouble there is reported, not failed). CI runs it after the build.
enum WeatherSelfTest {
    private static var failures = 0
    private static var checks = 0

    private static func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
        checks += 1
        if ok { print("PASS  \(name)") } else { failures += 1; print("FAIL  \(name)  \(detail())") }
    }

    /// Every one of these holds. (A list rather than a chain of &&, which is slow for the compiler to type-check.)
    private static func all(_ conditions: Bool...) -> Bool { !conditions.contains(false) }

    private static func near(_ a: Double?, _ b: Double, _ tol: Double = 0.05) -> Bool { a.map { abs($0 - b) <= tol } ?? false }

    private static func json(_ s: String) -> [String: Any] {
        ((try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any]) ?? [:]
    }

    static func run(live: Bool) -> Never {
        maths()
        parsers()
        stations()
        ladder()
        if live { liveFetch() }
        print(failures == 0 ? "weather self-test: all \(checks) checks passed" : "weather self-test: \(failures) of \(checks) checks FAILED")
        exit(failures == 0 ? 0 : 1)
    }

    // MARK: Units and geometry

    private static func maths() {
        let hi = WeatherMath.cToF(WeatherMath.feelsLike(tempC: 36, humidity: 60, windMS: 2))
        check("heat index 96.8°F at 60%", abs(hi - 118.6) < 1, "\(hi)")
        let wc = WeatherMath.cToF(WeatherMath.feelsLike(tempC: WeatherMath.fToC(0), humidity: 50, windMS: 15 / WeatherMath.mphPerMS))
        check("wind chill 0°F at 15 mph", abs(wc + 19.4) < 1, "\(wc)")
        check("mild air feels like itself", near(WeatherMath.feelsLike(tempC: 18, humidity: 50, windMS: 3), 18))
        check("compass", all(WeatherMath.compass(225) == "SW", WeatherMath.compass(350) == "N", WeatherMath.compass(0) == "N", WeatherMath.compass(90) == "E"))
        let us = WeatherFormat(units: .us), si = WeatherFormat(units: .metric)
        check("formats", all(us.temp(22) == "72°", si.temp(22) == "22°", us.distanceShort(5) == "3mi", si.distanceShort(5) == "5km",
              us.rateShort(10) == "0.4\"", si.rateShort(10) == "10mm"), "\(us.temp(22)) \(us.distanceShort(5)) \(us.rateShort(10))")
        let t = TileMath.tile(lat: 33.69, lon: -78.89, zoom: 7)
        let c = TileMath.corner(x: t.x, y: t.y, zoom: 7), c2 = TileMath.corner(x: t.x + 1, y: t.y + 1, zoom: 7)
        check("radar tile for Myrtle Beach", all(t.x == 35, t.y == 51, near(c.lon, -81.5625, 0.001), near(c.lat, 34.307, 0.01),
              c.lat > 33.69, c2.lat < 33.69, c.lon < -78.89, c2.lon > -78.89), "\(t) \(c) \(c2)")
        check("radar zoom", all(WeatherRadar.zoom(widthMeters: 420_000, lat: 33.69) == 7, WeatherRadar.zoom(widthMeters: 420_000, lat: 48) == 7,
              WeatherRadar.zoom(widthMeters: 161_000, lat: 33.69) == 8, WeatherRadar.zoom(widthMeters: 80_500, lat: 33.69) == 9,
              WeatherRadar.zoom(widthMeters: 805_000, lat: 33.69) == 6, WeatherRadar.zoom(widthMeters: 40_250, lat: 33.69) == 10,
              WeatherRadar.Span.width(.auto, outlook: .clear) == 420_000, WeatherRadar.Span.width(.auto, outlook: .rainForecast) == 161_000,
              WeatherRadar.Span.width(.auto, outlook: .raining) == 80_500, WeatherRadar.Span.width(.tight, outlook: .clear) == 40_250))
        let rv = WeatherRadar.rainViewerFrames(json(#"{"host":"https://t.example","radar":{"past":[{"time":1000,"path":"/v2/radar/a"},{"time":1600,"path":"/v2/radar/b"},{"time":2200,"path":"/v2/radar/c"}]}}"#))
        check("rainviewer frames", all(rv.count == 3, rv.first?.base == "https://t.example/v2/radar/a", rv.first?.age == 20, rv.last?.age == 0,
              WeatherRadar.rainViewerZoom(widthMeters: 420_000, lat: 33.69) == 6, WeatherRadar.rainViewerZoom(widthMeters: 40_250, lat: 33.69) == 7,
              WeatherRadar.Style.rainViewer.covers(lat: 51.5, lon: -0.1), !WeatherRadar.Style.enhanced.covers(lat: 51.5, lon: -0.1)))
        check("radar coverage", WeatherRadar.covers(lat: 33.69, lon: -78.89) && !WeatherRadar.covers(lat: 51.5, lon: -0.1))
        // the OpenStreetMap base map: a tiny vector tile (a city point and a water square) decodes, and the map's
        // projection puts the place at the middle of the picture and a point to the east to its right
        let tile = MVT.decode(Data(base64Encoded: "GkIKBXBsYWNlEg8SBAAAAQEYASIFCYAggBAaBWNsYXNzGgRuYW1lIgYKBGNpdHkiDgoMTXlydGxlIEJlYWNoKIAgeAIaIAoFd2F0ZXISEhgDIg4JAAAayAEAAMgBxwEAByiAIHgC") ?? Data()) ?? []
        let place = tile.first { $0.name == "place" }?.features.first, water = tile.first { $0.name == "water" }?.features.first
        check("map tiles decode", all(tile.count == 2, place?.string("name") == "Myrtle Beach", place?.string("class") == "city",
              place?.type == 1, place?.rings.first?.first?.x == 2048, place?.rings.first?.first?.y == 1024,
              water?.type == 3, water?.rings.first?.count == 4, water?.rings.first?[1].x == 100), "\(tile.map(\.name))")
        let zf = OSMMap.zoom(widthMeters: 420_000, points: 368, lat: 33.69)
        let mid = OSMMap.world(lat: 33.69, lon: -78.89, zoom: zf), east = OSMMap.world(lat: 33.69, lon: -78.0, zoom: zf)
        let across = (east.x - mid.x) / 368 * 420_000          // metres from the place to 0.89° east, per the map
        check("map scale", all(zf > 6, zf < 7, east.x > mid.x, abs(across - 82_300) < 2_000), "zoom \(zf), \(Int(across)) m")
        check("typed coordinates", WeatherLocation.parseCoordinate("33.69, -78.89").map { near($0.lat, 33.69) && near($0.lon, -78.89) } ?? false)
        check("a ZIP code is not a coordinate", WeatherLocation.parseCoordinate("29577") == nil && WeatherLocation.parseCoordinate("Cornelius, NC") == nil)
        let m = splitMeasure("29.92 inHg"), dash = splitMeasure("--.-"), neg = splitMeasure("-5.2")
        check("measure splitting", all(near(m?.value, 29.92), m?.unit == "inhg", dash == nil, near(neg?.value, -5.2), splitMeasure("79%")?.unit == "%"))
    }

    // MARK: Forecast services

    private static func parsers() {
        let sky: [(String, SkyCondition)] = [
            ("Mostly Cloudy", .cloudy), ("Partly Sunny", .partlyCloudy), ("Sunny", .clear), ("Mostly Clear", .partlyCloudy),
            ("Chance Showers And Thunderstorms", .thunder), ("Light Rain", .rain), ("Scattered Showers", .rain), ("Heavy Rain", .heavyRain),
            ("Patchy Fog", .fog), ("Slight Chance Light Snow", .snow), ("Freezing Rain", .sleet), ("tsra_hi", .thunder), ("bkn", .cloudy),
            ("skc", .clear), ("", .unknown),
        ]
        let wrong = sky.filter { SkyCondition.from(text: $0.0) != $0.1 }.map { "\($0.0)→\(SkyCondition.from(text: $0.0))" }
        check("sky from Weather Service wording", wrong.isEmpty, wrong.joined(separator: ", "))
        check("sky from WMO codes", all(SkyCondition.from(wmo: 0) == .clear, SkyCondition.from(wmo: 3) == .cloudy, SkyCondition.from(wmo: 63) == .rain,
              SkyCondition.from(wmo: 82) == .heavyRain, SkyCondition.from(wmo: 95) == .thunder, SkyCondition.from(wmo: 73) == .snow))

        // api.weather.gov /stations/{id}/observations/latest
        let obs = NWSProvider.parseObservation(json("""
        {"properties":{"timestamp":"2026-11-28T15:56:00+00:00","textDescription":"Mostly Cloudy",
          "icon":"https://api.weather.gov/icons/land/night/bkn?size=medium",
          "temperature":{"unitCode":"wmoUnit:degC","value":18.3},"windDirection":{"value":220},
          "windSpeed":{"unitCode":"wmoUnit:km_h-1","value":18},"windGust":{"value":null},
          "barometricPressure":{"value":101730},"seaLevelPressure":{"value":101690},
          "relativeHumidity":{"value":64.2},"windChill":{"value":null},"heatIndex":{"value":null},
          "precipitationLastHour":{"value":null}}}
        """))
        check("Weather Service observation", all(near(obs.tempC, 18.3), near(obs.windMS, 5.0), obs.gustMS == nil, near(obs.pressureHPa, 1016.9),
              near(obs.humidity, 64.2), obs.sky == .cloudy, !obs.isDay, obs.observedAt != nil),
              "\(obs)")
        check("icon code", NWSProvider.iconCode("https://api.weather.gov/icons/land/day/tsra_hi,40?size=medium") == "tsra_hi")

        // api.weather.gov /gridpoints/…/forecast/hourly
        let hourly = NWSProvider.parseHourly(json("""
        {"properties":{"periods":[
          {"number":1,"startTime":"2026-11-28T11:00:00-05:00","isDaytime":true,"temperature":64,"temperatureUnit":"F",
           "probabilityOfPrecipitation":{"unitCode":"wmoUnit:percent","value":20},"windSpeed":"10 mph","shortForecast":"Partly Sunny"},
          {"number":2,"startTime":"2026-11-28T12:00:00-05:00","isDaytime":true,"temperature":66,"temperatureUnit":"F",
           "probabilityOfPrecipitation":{"unitCode":"wmoUnit:percent","value":null},"windSpeed":"12 mph","shortForecast":"Chance Rain Showers"}]}}
        """))
        check("Weather Service hourly forecast", all(hourly.hours.count == 2, near(hourly.hours[0].tempC, 17.78), near(hourly.hours[0].pop, 20),
              hourly.hours[1].pop == nil, hourly.hours[1].sky == .rain, hourly.first?.sky == .partlyCloudy, hourly.first?.day == true,
              near(hourly.hours[1].time.timeIntervalSince(hourly.hours[0].time), 3600)), "\(hourly)")
        let merged = NWSProvider.merge(observation: WeatherNow(), hours: hourly.hours, first: hourly.first, place: "Myrtle Beach, SC")
        check("a silent station falls back to the forecast", all(near(merged.now.tempC, 17.78), merged.now.sky == .partlyCloudy, merged.place == "Myrtle Beach, SC"))

        // api.weather.gov /alerts/active?point=…
        let alerts = NWSProvider.parseAlerts(json("""
        {"features":[
          {"properties":{"event":"Tornado Warning","status":"Actual","messageType":"Alert","headline":"Tornado Warning issued","expires":"2026-11-28T17:00:00-05:00","ends":"2026-11-28T16:45:00-05:00"}},
          {"properties":{"event":"Rip Current Statement","status":"Actual","messageType":"Update","headline":"Rip Current Statement","expires":"2026-11-29T00:00:00-05:00","ends":null}},
          {"properties":{"event":"Flood Warning","status":"Actual","messageType":"Cancel","headline":"cancelled","expires":"2026-11-28T17:00:00-05:00"}},
          {"properties":{"event":"Severe Thunderstorm Warning","status":"Test","messageType":"Alert","headline":"test"}}]}
        """))
        check("Weather Service alerts", all(alerts.count == 2, alerts[0].warningCode == "TOR", alerts[1].warningCode == nil, alerts[0].expires != nil,
              alerts[0].expires! < alerts[1].expires!), "\(alerts)")
        check("warning codes", all(WeatherAlert(event: "Severe Thunderstorm Warning", headline: "", expires: nil).warningCode == "SVR",
              WeatherAlert(event: "Flash Flood Warning", headline: "", expires: nil).warningCode == "FFW",
              WeatherAlert(event: "Hurricane Warning", headline: "", expires: nil).warningCode == "HUR",
              WeatherAlert(event: "Tornado Watch", headline: "", expires: nil).warningCode == nil,
              WeatherAlert(event: "Wind Advisory", headline: "", expires: nil).warningCode == nil))

        // api.open-meteo.com /v1/forecast (timeformat=unixtime, wind in m/s)
        let t0 = 1_795_878_000.0
        let om = OpenMeteoProvider.parse(json("""
        {"current":{"time":\(Int(t0)),"temperature_2m":12.4,"relative_humidity_2m":71,"apparent_temperature":10.9,"is_day":0,
           "precipitation":0.0,"weather_code":3,"pressure_msl":1009.6,"wind_speed_10m":4.2,"wind_gusts_10m":9.8,"wind_direction_10m":250},
         "hourly":{"time":[\(Int(t0)),\(Int(t0) + 3600),\(Int(t0) + 7200)],"temperature_2m":[12.4,12.0,11.1],
           "precipitation_probability":[10,55,80],"weather_code":[3,61,63]},
         "minutely_15":{"time":[\(Int(t0)),\(Int(t0) + 900),\(Int(t0) + 1800),\(Int(t0) + 2700)],"precipitation":[0.0,0.0,0.3,0.6]},
         "daily":{"time":[\(Int(t0))],"precipitation_sum":[1.8]}}
        """), now: Date(timeIntervalSince1970: t0 + 300))
        check("Open-Meteo forecast", all(om != nil, near(om?.now.tempC, 12.4), near(om?.now.feelsC, 10.9), near(om?.now.gustMS, 9.8),
              om?.now.sky == .cloudy, om?.now.isDay == false, om?.hours.count == 3, om?.hours[2].sky == .rain,
              near(om?.now.rainRateMMH, 0), near(om?.now.rainTodayMM, 1.8), om?.minutesToRain == 25), "\(String(describing: om))")
        let keyed = OpenMeteoProvider(apiKey: " abc123 ").url(lat: 51.5, lon: -0.12)?.absoluteString ?? ""
        let free = OpenMeteoProvider().url(lat: 51.5, lon: -0.12)?.absoluteString ?? ""
        check("Open-Meteo key switches to the customer endpoint", all(keyed.hasPrefix("https://customer-api.open-meteo.com/"), keyed.contains("apikey=abc123"),
              free.hasPrefix("https://api.open-meteo.com/"), !free.contains("apikey")), keyed)
    }

    // MARK: Stations

    private static func stations() {
        // Tempest hub broadcasts (the layouts in WeatherFlow's UDP reference)
        var tempest = TempestState()
        let now = Date(timeIntervalSince1970: 1_588_948_700)
        let a = tempest.apply(Data("""
        {"serial_number":"ST-00000512","type":"obs_st","hub_sn":"HB-00013030",
         "obs":[[1588948614,0.18,0.22,0.27,144,6,1017.57,22.37,50.26,328,0.03,3,0.25,1,7,2,2.410,1]],"firmware_revision":129}
        """.utf8), now: now)
        check("Tempest observation", all(a, near(tempest.reading.tempC, 22.37), near(tempest.reading.humidity, 50.26), near(tempest.reading.pressureHPa, 1017.57),
              near(tempest.reading.windMS, 0.22), near(tempest.reading.gustMS, 0.27), near(tempest.reading.rainRateMMH, 15),
              near(tempest.reading.rainTodayMM, 0.25), tempest.serial == "ST-00000512"), "\(tempest.reading)")
        _ = tempest.apply(Data(#"{"serial_number":"ST-00000512","type":"rapid_wind","hub_sn":"HB-00013030","ob":[1588948620,2.3,128]}"#.utf8), now: now)
        check("Tempest rapid wind", all(near(tempest.reading.windMS, 2.3), near(tempest.reading.windDir, 128), near(tempest.reading.gustMS, 2.3)))
        _ = tempest.apply(Data(#"{"serial_number":"ST-00000512","type":"evt_strike","hub_sn":"HB-00013030","evt":[1588948650,27,3848]}"#.utf8), now: now)
        check("Tempest lightning strike", tempest.strikes.count == 1 && near(tempest.strikes.first?.km, 27))
        check("Tempest ignores other chatter", !tempest.apply(Data(#"{"type":"hub_status","serial_number":"HB-00013030","uptime":1670133}"#.utf8), now: now)
              && !tempest.apply(Data("not json".utf8), now: now))
        // with a station ID: only that station's serials count
        var mine = TempestState()
        let other = mine.apply(Data(#"{"serial_number":"ST-00099999","type":"rapid_wind","hub_sn":"HB-00099999","ob":[1588948620,9.9,10]}"#.utf8), now: now, only: ["ST-00000512", "HB-00013030"])
        let own = mine.apply(Data(#"{"serial_number":"ST-00000512","type":"rapid_wind","hub_sn":"HB-00013030","ob":[1588948620,2.3,128]}"#.utf8), now: now, only: ["ST-00000512", "HB-00013030"])
        check("Tempest keeps to its own station", !other && own && near(mine.reading.windMS, 2.3))
        // Tempest's online service (observations/station/<id> and stations/<id>)
        var cloud = TempestCloudState()
        let obs = (try? JSONSerialization.jsonObject(with: Data("""
        {"station_id":12345,"station_name":"Back Yard","public_name":"Back Yard","latitude":35.4868,"longitude":-80.8601,"timezone":"America/New_York",
         "status":{"status_code":0,"status_message":"SUCCESS"},"station_units":{"units_temp":"f","units_wind":"mph"},
         "obs":[{"timestamp":1588948614,"air_temperature":22.4,"barometric_pressure":990.1,"station_pressure":990.1,"sea_level_pressure":1017.6,
                 "relative_humidity":50,"precip":0.25,"precip_accum_local_day":3.5,"wind_avg":2.1,"wind_direction":144,"wind_gust":4.0,"wind_lull":0.5,
                 "feels_like":22.9,"lightning_strike_last_epoch":1588948000,"lightning_strike_last_distance":12,"lightning_strike_count":1}]}
        """.utf8))) as? [String: Any] ?? [:]
        let got = cloud.apply(observation: obs, now: now)
        check("Tempest online observation", all(got, near(cloud.reading.tempC, 22.4), near(cloud.reading.humidity, 50), near(cloud.reading.pressureHPa, 1017.6),
              near(cloud.reading.windMS, 2.1), near(cloud.reading.gustMS, 4.0), near(cloud.reading.rainRateMMH, 15), near(cloud.reading.rainTodayMM, 3.5),
              near(cloud.reading.feelsC, 22.9), cloud.name == "Back Yard", near(cloud.coordinate?.lat, 35.4868), cloud.strikes.count == 1), "\(cloud.reading)")
        let refused = (try? JSONSerialization.jsonObject(with: Data(#"{"status":{"status_code":401,"status_message":"UNAUTHORIZED"}}"#.utf8))) as? [String: Any] ?? [:]
        check("Tempest online refusal", TempestCloudState.refusal(refused) == "UNAUTHORIZED" && TempestCloudState.refusal(obs) == nil)
        let meta = (try? JSONSerialization.jsonObject(with: Data(#"{"stations":[{"station_id":12345,"name":"Back Yard","devices":[{"device_id":1,"serial_number":"HB-00013030","device_type":"HB"},{"device_id":2,"serial_number":"ST-00000512","device_type":"ST"}]}],"status":{"status_code":0}}"#.utf8))) as? [String: Any] ?? [:]
        check("Tempest station serials", TempestCloudState.serials(station: meta) == ["HB-00013030", "ST-00000512"])

        // Ecowitt gateway, set to US units, with the lightning sensor
        var eco = EcowittState()
        let e1 = eco.apply(json("""
        {"common_list":[{"id":"0x02","val":"64.4","unit":"F"},{"id":"0x07","val":"79%"},{"id":"0x03","val":"57.7","unit":"F"},
           {"id":"0x0B","val":"4.47 mph"},{"id":"0x0C","val":"11.2 mph"},{"id":"0x0A","val":"220"}],
         "rain":[{"id":"0x0D","val":"0.00 in"},{"id":"0x0E","val":"0.30 in/Hr"},{"id":"0x10","val":"0.12 in"}],
         "wh25":[{"intemp":"71.2","unit":"F","inhumi":"45%","abs":"29.80 inHg","rel":"29.92 inHg"}],
         "lightning":[{"distance":"8.7 mi","timestamp":"--/--/---- --:--:--","count":"0","battery":"5"}]}
        """), now: now)
        check("Ecowitt live data (US units)", all(e1, near(eco.reading.tempC, 18.0), near(eco.reading.humidity, 79), near(eco.reading.windMS, 2.0, 0.01),
              near(eco.reading.gustMS, 5.0, 0.01), near(eco.reading.rainRateMMH, 7.62), near(eco.reading.rainTodayMM, 3.05, 0.01),
              near(eco.reading.pressureHPa, 1013.2, 0.1), eco.hasLightning, eco.strikes.isEmpty), "\(eco.reading) \(eco.strikes)")
        _ = eco.apply(json("""
        {"common_list":[{"id":"0x02","val":"17.7","unit":"C"},{"id":"0x0B","val":"1.6 m/s"}],
         "lightning":[{"distance":"12 km","timestamp":"--/--/---- --:--:--","count":"1","battery":"5"}]}
        """), now: now.addingTimeInterval(30))
        check("Ecowitt metric units and a new strike", all(near(eco.reading.tempC, 17.7), near(eco.reading.windMS, 1.6), eco.strikes.count == 1,
              near(eco.strikes.first?.km, 12)), "\(eco.strikes)")
        check("Ecowitt rejects another device's reply", !EcowittState().apply0(json(#"{"data":{"conditions":[]}}"#)))

        // Davis WeatherLink Live
        let davis = DavisParser.parse(json("""
        {"data":{"did":"001D0A700002","ts":1531754005,"conditions":[
          {"lsid":48308,"data_structure_type":1,"txid":1,"temp":62.7,"hum":1.1,"dew_point":-0.3,"heat_index":5.5,"wind_chill":6.0,
           "wind_speed_last":2,"wind_dir_last":201,"wind_speed_hi_last_10_min":8,"rain_size":1,"rain_rate_last":30,"rainfall_daily":63},
          {"lsid":3187671188,"data_structure_type":4,"temp_in":78.0,"hum_in":41.1},
          {"lsid":48307,"data_structure_type":3,"bar_sea_level":30.008,"bar_trend":null,"bar_absolute":30.008}]},"error":null}
        """), now: now)
        check("Davis WeatherLink Live", all(near(davis?.tempC, 17.06), near(davis?.windMS, 0.894, 0.01), near(davis?.gustMS, 3.576, 0.01),
              near(davis?.rainRateMMH, 7.62), near(davis?.rainTodayMM, 16.0, 0.01), near(davis?.pressureHPa, 1016.2, 0.1)),
              "\(String(describing: davis))")
        check("Davis rejects another device's reply", DavisParser.parse(json(#"{"common_list":[]}"#)) == nil)
    }

    // MARK: The priority ladder

    private static func ladder() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        func input(_ at: TimeInterval = 0, temp: Double? = 22, sky: SkyCondition = .clear, _ change: (inout WeatherLadderInput) -> Void = { _ in }) -> WeatherLadderInput {
            var i = WeatherLadderInput()
            i.now = t0.addingTimeInterval(at)
            var n = WeatherNow()
            n.tempC = temp; n.sky = sky; n.humidity = 50; n.windMS = 2
            i.current = n
            i.updatedAt = i.now
            change(&i)
            return i
        }
        let tornado = WeatherAlert(event: "Tornado Warning", headline: "", expires: t0.addingTimeInterval(1800))
        let advisory = WeatherAlert(event: "Wind Advisory", headline: "", expires: t0.addingTimeInterval(7200))
        let allCaps: StationCapabilities = [.temperature, .wind, .rain, .lightning, .pressure]

        var l = WeatherLadder()
        var t = l.evaluate(input())
        check("baseline: glyph and temperature", all(t.rung == .baseline, t.text == "72°", t.symbol == "sun.max.fill", !t.dot, !t.dim, t.tint == .plain), "\(t)")
        t = l.evaluate(input { $0.current?.isDay = false })
        check("baseline at night", t.symbol == "moon.stars.fill")

        // warnings outrank everything, and what they outrank becomes the dot
        t = l.evaluate(input { $0.alerts = [advisory, tornado]; $0.station = allCaps; $0.strikes = [LightningStrike(time: t0.addingTimeInterval(-60), km: 5)] })
        check("a tornado warning takes the tile", all(t.rung == .warning, t.text == "TOR", t.symbol == "tornado", t.tint == .red, t.dot, t.active.count == 3), "\(t)")
        t = l.evaluate(input(1900) { $0.alerts = [tornado] })
        check("a warning clears when it expires", t.rung == .baseline && !t.dot, "\(t)")

        // lightning: needs a station that senses it, shows the closest recent strike, holds 30 minutes
        l = WeatherLadder()
        let strike = LightningStrike(time: t0.addingTimeInterval(-120), km: 5)
        t = l.evaluate(input { $0.station = allCaps; $0.strikes = [strike, LightningStrike(time: t0.addingTimeInterval(-30), km: 9)] })
        check("lightning takes the tile", all(t.rung == .lightning, t.text == "3mi", t.tint == .yellow, t.reason.contains("2 min ago")), "\(t)")
        t = l.evaluate(input(20 * 60) { $0.station = allCaps; $0.strikes = [strike] })
        check("lightning holds for 30 minutes", t.rung == .lightning, "\(t)")
        t = l.evaluate(input(31 * 60) { $0.station = allCaps; $0.strikes = [strike] })
        check("lightning lets go after 30 minutes", t.rung == .baseline, "\(t)")
        t = l.evaluate(input { $0.station = [.temperature, .wind]; $0.strikes = [strike] })
        check("no lightning rung without a lightning sensor", t.rung == .baseline)
        t = l.evaluate(input { $0.station = allCaps; $0.strikes = [LightningStrike(time: t0.addingTimeInterval(-60), km: 30)] })
        check("distant lightning is ignored", t.rung == .baseline)
        l.settings.units = .metric
        t = l.evaluate(input { $0.station = allCaps; $0.strikes = [strike] })
        check("metric lightning distance", t.text == "5km", t.text)

        // wind: enters at 30 mph, stays down to 25, then holds 10 minutes
        l = WeatherLadder()
        t = l.evaluate(input { $0.current?.gustMS = 13 })
        check("29 mph gusts don't trip the wind rung", t.rung == .baseline, "\(t)")
        t = l.evaluate(input(10) { $0.current?.gustMS = 14 })
        check("31 mph gusts take the tile", all(t.rung == .wind, t.text == "31", t.symbol == "wind"), "\(t)")
        t = l.evaluate(input(20) { $0.current?.gustMS = 12 })
        check("wind stays above its exit threshold", t.rung == .wind && t.text == "27", "\(t)")
        t = l.evaluate(input(30) { $0.current?.gustMS = 10 })
        check("wind holds after dropping", t.rung == .wind, "\(t)")
        t = l.evaluate(input(30 + 11 * 60) { $0.current?.gustMS = 10 })
        check("wind lets go after 10 calm minutes", t.rung == .baseline, "\(t)")

        // rain: heavy rain shows its rate, light rain only changes the glyph, rain on the way shows a chance or a countdown
        l = WeatherLadder()
        t = l.evaluate(input { $0.current?.rainRateMMH = 10 })
        check("heavy rain takes the tile", all(t.rung == .heavyRain, t.text == "0.4\"", t.symbol == "cloud.heavyrain.fill"), "\(t)")
        l = WeatherLadder()
        t = l.evaluate(input { $0.current?.rainRateMMH = 1 })
        check("light rain changes the glyph only", all(t.rung == .baseline, t.text == "72°", t.symbol == "cloud.rain.fill"), "\(t)")
        t = l.evaluate(input { $0.nextHourPop = 70 })
        check("rain likely within the hour", all(t.rung == .rainSoon, t.text == "70%", t.symbol == "umbrella.fill"), "\(t)")
        t = l.evaluate(input(60) { $0.nextHourPop = 55 })
        check("rain chance stays above its exit threshold", t.rung == .rainSoon, "\(t)")
        t = l.evaluate(input(120) { $0.nextHourPop = 70; $0.minutesToRain = 12 })
        check("a countdown when the source has 15-minute data", t.rung == .rainSoon && t.text == "12m", "\(t)")
        t = l.evaluate(input(180, sky: .rain) { $0.nextHourPop = 90 })
        check("no 'rain soon' while it's raining", t.rung == .baseline && t.symbol == "cloud.rain.fill", "\(t)")

        // dangerous temperatures show the feels-like figure
        l = WeatherLadder()
        t = l.evaluate(input(temp: 36) { $0.current?.humidity = 60 })
        check("heat index takes the tile", all(t.rung == .temperature, t.text == "119°", t.tint == .amber), "\(t)")
        l = WeatherLadder()
        t = l.evaluate(input(temp: -12) { $0.current?.windMS = 8 })
        check("wind chill takes the tile", all(t.rung == .temperature, t.text == "-7°", t.tint == .blue, t.symbol == "thermometer.snowflake"), "\(t)")
        l = WeatherLadder()
        t = l.evaluate(input(temp: -5) { $0.current?.windMS = 0 })
        check("a freeze takes the tile", all(t.rung == .temperature, t.text == "23°", t.symbol == "snowflake"), "\(t)")
        t = l.evaluate(input(60, temp: 0.5) { $0.current?.windMS = 0 })
        check("a freeze stays within its margin", t.rung == .temperature, "\(t)")
        t = l.evaluate(input(120 + 11 * 60, temp: 4) { $0.current?.windMS = 0 })
        check("a freeze lets go once it warms", t.rung == .baseline && t.text == "39°", "\(t)")

        // advisories, stale data, the user's switches
        l = WeatherLadder()
        t = l.evaluate(input { $0.alerts = [advisory] })
        check("an advisory is a dot, not a number", all(t.rung == .baseline, t.text == "72°", t.dot), "\(t)")
        t = l.evaluate(input { $0.updatedAt = t0.addingTimeInterval(-30 * 60) })
        check("stale after 20 minutes", t.dim && t.text == "72°", "\(t)")
        t = l.evaluate(input { $0.updatedAt = t0.addingTimeInterval(-2 * 3600) })
        check("blank after an hour", t.dim && t.text == "--°", "\(t)")
        t = l.evaluate(input { $0.current = nil; $0.updatedAt = nil; $0.alerts = [tornado] })
        check("a warning shows even with no reading", t.rung == .warning && t.text == "TOR", "\(t)")
        l.settings.temperatureOnly = true
        t = l.evaluate(input { $0.alerts = [tornado] })
        check("temperature only: pinned, with the dot", all(t.rung == .baseline, t.text == "72°", t.dot), "\(t)")
        l = WeatherLadder()
        l.settings.disabled = [.wind]
        t = l.evaluate(input { $0.current?.gustMS = 20 })
        check("a rung switched off stays off", t.rung == .baseline && !t.dot, "\(t)")
        l = WeatherLadder()
        l.settings.gustMS = 20 / WeatherMath.mphPerMS
        t = l.evaluate(input { $0.current?.gustMS = 10 })
        check("the gust threshold is adjustable", t.rung == .wind, "\(t)")
    }

    // MARK: The real services

    private static func wait(_ seconds: TimeInterval, until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1)) }
    }

    private static func liveFetch() {
        let lat = 33.69, lon = -78.89       // Myrtle Beach, SC
        print("---- live: api.weather.gov and the Iowa Mesonet radar tiles (reported, not failed) ----")
        var finished = 0
        let nws = NWSProvider()
        nws.fetch(lat: lat, lon: lon) { r in
            switch r {
            case .success(let rep):
                let f = WeatherFormat(units: .us)
                print("LIVE  forecast for \(rep.place ?? "?"): \(rep.now.tempC.map(f.temp) ?? "no temperature") \(rep.now.sky.title), "
                      + "\(rep.hours.count) hours, next-hour rain chance \(rep.hours.first?.pop.map { String(format: "%.0f%%", $0) } ?? "n/a"), "
                      + "observed \(rep.now.observedAt.map { "\(Int(Date().timeIntervalSince($0) / 60)) min ago" } ?? "n/a")")
            case .failure(let e): print("LIVE  forecast failed: \(e.localizedDescription)")
            }
            finished += 1
        }
        NWSProvider.alerts(lat: lat, lon: lon) { r in
            switch r {
            case .success(let a): print("LIVE  \(a.count) active alert(s)" + (a.isEmpty ? "" : ": " + a.map(\.event).joined(separator: ", ")))
            case .failure(let e): print("LIVE  alerts failed: \(e.localizedDescription)")
            }
            finished += 1
        }
        let t = TileMath.tile(lat: lat, lon: lon, zoom: 7)
        for layer in ["nexrad-n0q-900913", "nexrad-n0q-900913-m50m"] {
            let url = URL(string: "https://mesonet.agron.iastate.edu/cache/tile.py/1.0.0/\(layer)/7/\(t.x)/\(t.y).png")!
            WeatherHTTP.data(url) { r in
                switch r {
                case .success(let d): print("LIVE  radar tile \(layer): \(d.count) bytes, PNG \(d.starts(with: [0x89, 0x50, 0x4E, 0x47]))")
                case .failure(let e): print("LIVE  radar tile \(layer) failed: \(e.localizedDescription)")
                }
                finished += 1
            }
        }
        WeatherHTTP.json(URL(string: "https://api.rainviewer.com/public/weather-maps.json")!) { r in
            guard case .success(let j) = r, let f = WeatherRadar.rainViewerFrames(j).last else {
                print("LIVE  rainviewer frame list failed"); finished += 1
                return
            }
            let z = WeatherRadar.rainViewerZoom(widthMeters: 420_000, lat: lat), rt = TileMath.tile(lat: lat, lon: lon, zoom: z)
            print("LIVE  rainviewer: \(WeatherRadar.rainViewerFrames(j).count) frames, newest \(f.base)")
            WeatherHTTP.data(URL(string: "\(f.base)/512/\(z)/\(rt.x)/\(rt.y)/2/1_1.png")!) { r in
                switch r {
                case .success(let d): print("LIVE  rainviewer tile z\(z): \(d.count) bytes, PNG \(d.starts(with: [0x89, 0x50, 0x4E, 0x47]))")
                case .failure(let e): print("LIVE  rainviewer tile failed: \(e.localizedDescription)")
                }
                finished += 1
            }
        }
        wait(40) { finished >= 5 }
        if finished < 5 { print("LIVE  timed out waiting for \(5 - finished) reply(ies)") }
    }
}

private extension EcowittState {
    /// `apply` on a fresh copy (for a one-line rejection check).
    func apply0(_ o: [String: Any]) -> Bool { var c = self; return c.apply(o) }
}
