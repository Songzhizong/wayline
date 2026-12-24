import Foundation
import Testing
import WaylineBridgeMihomo

@Test func dnsAttemptsDistinguishCancellationAndMissingEvidence() throws {
    let data = """
        {"Policy":true,"Attempts":[
          {"Server":"A","Route":"direct","Stage":"response","Failure":"unobserved","Code":0,"MS":0,"Connected":false},
          {"Server":"B","Route":"direct","Stage":"response","Failure":"cancelled","Code":0,"MS":7,"Connected":true},
          {"Server":"C","Route":"direct","Stage":"response","Failure":"timeout","Code":0,"MS":5000,"Connected":false},
          {"Server":"D","Route":"group","Stage":"response","Failure":"","Code":0,"MS":2,"Connected":true}]}
        """
    let report = try JSONDecoder().decode(DNSProbeReport.self, from: Data(data.utf8))
    let attempts = try #require(report.attempts)
    #expect(attempts.map(\.confirmed) == [false, true, false, false])
    #expect(Set(attempts.map(\.failureTitle)).count == 4)
}
