import Foundation
import Testing
@testable import Sleepypod

@Suite("Free Sleep settings decoding")
struct FreeSleepSettingsDecodingTests {
    /// Shape captured from free-sleep 3.0.3 `/api/settings`. It has no `rebootTime`.
    private static let freeSleepPayload = """
    {
      "id": "e40d4a94-50e3-46aa-b775-1b517c765267",
      "timeZone": "America/New_York",
      "temperatureFormat": "fahrenheit",
      "rebootDaily": true,
      "primePodDaily": {"enabled": true, "time": "14:00"},
      "left": {
        "name": "Left",
        "awayMode": false,
        "scheduleOverrides": {
          "temperatureSchedules": {"disabled": false, "expiresAt": ""},
          "alarm": {"disabled": false, "timeOverride": "", "expiresAt": ""}
        },
        "taps": {
          "doubleTap": {"type": "temperature", "change": "decrement", "amount": 1},
          "tripleTap": {"type": "temperature", "change": "increment", "amount": 1},
          "quadTap": {"type": "alarm", "behavior": "dismiss", "snoozeDuration": 60, "inactiveAlarmBehavior": "power"}
        }
      },
      "right": {
        "name": "Right",
        "awayMode": false,
        "scheduleOverrides": {
          "temperatureSchedules": {"disabled": false, "expiresAt": ""},
          "alarm": {"disabled": false, "timeOverride": "", "expiresAt": ""}
        },
        "taps": {
          "doubleTap": {"type": "temperature", "change": "decrement", "amount": 1},
          "tripleTap": {"type": "temperature", "change": "increment", "amount": 1},
          "quadTap": {"type": "alarm", "behavior": "dismiss", "snoozeDuration": 60, "inactiveAlarmBehavior": "power"}
        }
      }
    }
    """

    @Test("Free Sleep settings without rebootTime decode")
    func freeSleepWithoutRebootTime() throws {
        let settings = try JSONDecoder().decode(PodSettings.self, from: Data(Self.freeSleepPayload.utf8))
        #expect(settings.rebootTime == nil)
        #expect(settings.left.name == "Left")
        #expect(settings.primePodDaily.enabled == true)
    }

    @Test("Core settings with rebootTime keep their value")
    func coreWithRebootTime() throws {
        let json = Self.freeSleepPayload.replacingOccurrences(
            of: "\"rebootDaily\": true,",
            with: "\"rebootDaily\": true, \"rebootTime\": \"04:30\","
        )
        let settings = try JSONDecoder().decode(PodSettings.self, from: Data(json.utf8))
        #expect(settings.rebootTime == "04:30")
    }
}
