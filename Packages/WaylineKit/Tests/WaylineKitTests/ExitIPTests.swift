import Testing
import Foundation
import WaylineDomain

private func report(_ source: ExitSource, _ json: String) -> ExitReport {
    ExitReport(source, ip: "203.0.113.42", data: Data(json.utf8))
}

@Test func exitQueryLimits() {
    #expect(ExitQuery.quality(.query, "2001:db8::1").url != nil)
    #expect(ExitQuery.quality(.query, "203.0.113.4?more").url == nil)
    #expect(ExitAddress(ExitReply(Data(#"{"ip":"bad"}"#.utf8))) == nil)
    let value = ExitAddress(ExitReply(Data(#"{"ip":"203.0.113.42","country_code":"jp","asn":64500}"#.utf8)))
    #expect(value?.country == "JP")
    #expect(value?.asn == "AS64500")
}

@Test func exitQualityEvidence() {
    let query = report(.query, #"{"risk":{"is_datacenter":false,"is_mobile":false,"is_proxy":true,"is_vpn":false,"is_tor":false}}"#)
    let locate = report(.locate, #"{"company":{"type":"isp"},"privacy":{"is_proxy":false,"is_vpn":false,"is_tor":false}}"#)
    let check = report(.check, #"{"status":"ok","203.0.113.42":{"network":{"type":"Residential"},"detections":{"proxy":false}}}"#)
    #expect(query.inferred && query.abuse == nil)
    #expect(ExitQuality([locate,query,check]).score == 93)
    #expect(ExitQuality([check]).score == nil)
    #expect(report(.query, "{}").failed)
    #expect(report(.query, #"{"risk":{"is_proxy":0}}"#).proxy == nil)
    let risk = report(.fallback, #"{"is_datacenter":true,"is_tor":true,"is_abuser":true}"#)
    let quality = ExitQuality([locate, risk])
    #expect(quality.kind == .hosting && quality.score == 0 && quality.grade == "风险")
}
