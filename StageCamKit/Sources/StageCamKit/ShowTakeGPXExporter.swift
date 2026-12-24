import Foundation

/// Strictly returns `nil` when location tagging is disabled or no samples were recorded.
public enum GPXTrackExporter {
    public static func render(_ take: ShowTakeSidecar) -> String? {
        guard take.locationTaggingEnabled else { return nil }
        var samples = take.locationTrack
        if samples.isEmpty, let start = take.startLocation {
            samples = [start]
        }
        guard !samples.isEmpty else { return nil }

        let samplesAreMonotonic = isMonotonicByTimestamp(samples)

        var lines: [String] = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<gpx version="1.1" creator="StageCam" xmlns="http://www.topografix.com/GPX/1/1" xmlns:stagecam="https://stagecam.littledog-inds.org/gpx/1">"#,
            "  <metadata>",
            "    <name>\(xmlEscape(take.displayTitle))</name>",
            "    <time>\(ShowTakeISO8601Codec.formatFractional(take.startedAtUTC))</time>",
            "  </metadata>",
        ]

        // Emit cue markers as GPX waypoints snapped to the nearest track point in time.
        for marker in take.markers {
            if let nearest = nearestSample(to: marker.timestampUTC, in: samples, monotonic: samplesAreMonotonic) {
                lines.append(
                    String(
                        format: #"  <wpt lat="%.7f" lon="%.7f">"#,
                        nearest.latitude, nearest.longitude
                    )
                )
                if let alt = nearest.altitudeMeters {
                    lines.append(String(format: "    <ele>%.2f</ele>", alt))
                }
                lines.append("    <time>\(ShowTakeISO8601Codec.formatFractional(marker.timestampUTC))</time>")
                lines.append("    <name>\(xmlEscape(marker.label))</name>")
                if let note = marker.note, !note.isEmpty {
                    lines.append("    <desc>\(xmlEscape(note))</desc>")
                }
                lines.append("  </wpt>")
            }
        }

        lines.append("  <trk>")
        lines.append("    <name>\(xmlEscape(take.displayTitle))</name>")
        lines.append("    <trkseg>")
        for sample in samples {
            lines.append(
                String(
                    format: #"      <trkpt lat="%.7f" lon="%.7f">"#,
                    sample.latitude, sample.longitude
                )
            )
            if let alt = sample.altitudeMeters {
                lines.append(String(format: "        <ele>%.2f</ele>", alt))
            }
            lines.append("        <time>\(ShowTakeISO8601Codec.formatFractional(sample.timestampUTC))</time>")
            if sample.speedMetersPerSecond != nil || sample.courseDegrees != nil {
                lines.append("        <extensions>")
                if let speed = sample.speedMetersPerSecond {
                    lines.append(String(format: "          <stagecam:speed>%.3f</stagecam:speed>", speed))
                }
                if let course = sample.courseDegrees {
                    lines.append(String(format: "          <stagecam:course>%.2f</stagecam:course>", course))
                }
                lines.append("        </extensions>")
            }
            lines.append("      </trkpt>")
        }
        lines.append("    </trkseg>")
        lines.append("  </trk>")
        lines.append("</gpx>")
        return lines.joined(separator: "\n") + "\n"
    }

    private static func isMonotonicByTimestamp(_ samples: [LocationSample]) -> Bool {
        guard samples.count > 1 else { return true }
        for i in 1..<samples.count {
            if samples[i].timestampUTC < samples[i - 1].timestampUTC {
                return false
            }
        }
        return true
    }

    private static func nearestSample(
        to date: Date,
        in samples: [LocationSample],
        monotonic: Bool
    ) -> LocationSample? {
        guard !samples.isEmpty else { return nil }
        guard monotonic, samples.count > 4 else {
            return samples.min { abs($0.timestampUTC.timeIntervalSince(date)) < abs($1.timestampUTC.timeIntervalSince(date)) }
        }
        // Binary search for the first index with timestampUTC >= date; preserve exact `<` tie-breaking
        // (preferring the earliest sample on equal distance).
        var lo = 0
        var hi = samples.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if samples[mid].timestampUTC < date {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        if lo == 0 { return samples[0] }
        if lo >= samples.count {
            // Walk back across any identical trailing timestamps to match `.min`'s earliest tie-break.
            var bestIdx = samples.count - 1
            let bestDist = abs(samples[bestIdx].timestampUTC.timeIntervalSince(date))
            while bestIdx > 0 && abs(samples[bestIdx - 1].timestampUTC.timeIntervalSince(date)) == bestDist {
                bestIdx -= 1
            }
            return samples[bestIdx]
        }
        let leftDist = abs(samples[lo - 1].timestampUTC.timeIntervalSince(date))
        let rightDist = abs(samples[lo].timestampUTC.timeIntervalSince(date))
        var bestIdx = (rightDist < leftDist) ? lo : (lo - 1)
        let bestDist = min(leftDist, rightDist)
        while bestIdx > 0 && abs(samples[bestIdx - 1].timestampUTC.timeIntervalSince(date)) == bestDist {
            bestIdx -= 1
        }
        return samples[bestIdx]
    }
}


internal func xmlEscape(_ raw: String) -> String {
    raw
        .replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
        .replacingOccurrences(of: "\"", with: "&quot;")
        .replacingOccurrences(of: "'", with: "&apos;")
}
