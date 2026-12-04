import Foundation
import ImageIO
import CoreLocation

struct PhotoCaptureMetadata: Codable, Sendable {
    var capturedAt: Date?
    var latitude: Double?
    var longitude: Double?
    var placeNames: [String] = []

    var coordinate: CLLocationCoordinate2D? {
        guard let latitude, let longitude else { return nil }
        let value = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        return CLLocationCoordinate2DIsValid(value) ? value : nil
    }

    static func read(_ url: URL, timeZone: TimeZone = .current) -> Self {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] else {
            return Self()
        }
        let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        let iptc = properties[kCGImagePropertyIPTCDictionary as String] as? [String: Any] ?? [:]
        let gps = properties[kCGImagePropertyGPSDictionary as String] as? [String: Any] ?? [:]
        let taken = exif[kCGImagePropertyExifDateTimeOriginal as String] as? String
        let offset = exif["OffsetTimeOriginal"] as? String
        let iptcDate = iptc[kCGImagePropertyIPTCDateCreated as String] as? String
        let iptcTime = iptc[kCGImagePropertyIPTCTimeCreated as String] as? String
        let captured = taken.flatMap { imageDate($0, offset: offset, timeZone: timeZone) }
            ?? iptcDate.flatMap { iptcDateTime($0, time: iptcTime, timeZone: timeZone) }

        func signed(_ key: CFString, reference: CFString, negative: String) -> Double? {
            guard let number = gps[key as String] as? NSNumber, number.doubleValue.isFinite else { return nil }
            return (gps[reference as String] as? String)?.uppercased() == negative
                ? -abs(number.doubleValue) : number.doubleValue
        }
        let latitude = signed(kCGImagePropertyGPSLatitude, reference: kCGImagePropertyGPSLatitudeRef, negative: "S")
        let longitude = signed(kCGImagePropertyGPSLongitude, reference: kCGImagePropertyGPSLongitudeRef, negative: "W")
        let names = [kCGImagePropertyIPTCSubLocation, kCGImagePropertyIPTCCity,
                     kCGImagePropertyIPTCProvinceState, kCGImagePropertyIPTCCountryPrimaryLocationName]
            .compactMap { iptc[$0 as String] as? String }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return Self(capturedAt: captured, latitude: latitude, longitude: longitude, placeNames: names)
    }

    private static func imageDate(_ date: String, offset: String?, timeZone: TimeZone) -> Date? {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.isLenient = false
        if let offset, offset.range(of: #"^[+-][0-9]{2}:[0-9]{2}$"#, options: .regularExpression) != nil {
            formatter.dateFormat = "yyyy:MM:dd HH:mm:ssXXXXX"
            return formatter.date(from: date + offset)
        }
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter.date(from: date)
    }

    private static func iptcDateTime(_ date: String, time: String?, timeZone: TimeZone) -> Date? {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.isLenient = false
        guard let time, !time.isEmpty else {
            formatter.dateFormat = "yyyyMMdd"
            return formatter.date(from: date)
        }
        formatter.dateFormat = time.count > 6 ? "yyyyMMddHHmmssZ" : "yyyyMMddHHmmss"
        return formatter.date(from: date + time)
    }
}
