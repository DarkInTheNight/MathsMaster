import Foundation
import Testing
@testable import MathsMasterCore

struct DetectLecturesJobTests {
    @Test func decodesStart() throws {
        let j = #"{"job_id":"dl_abc","status":"queued","progress":"Starting…","pages_done":0,"page_count":0}"#
        let r = try JSONCoding.decode(DetectLecturesJobStartResponse.self, from: Data(j.utf8))
        #expect(r.jobId == "dl_abc" && r.status == "queued" && r.pagesDone == 0)
    }

    @Test func decodesQueuedAndRunning() throws {
        let q = try JSONCoding.decode(DetectLecturesJobStatusResponse.self, from: Data(#"{"job_id":"dl_1","status":"queued","progress":"Starting…","pages_done":0,"page_count":0}"#.utf8))
        #expect(q.status == "queued" && q.result == nil && q.error == nil)
        let r = try JSONCoding.decode(DetectLecturesJobStatusResponse.self, from: Data(#"{"job_id":"dl_1","status":"running","progress":"Scanning pages 17–24 of 80…","pages_done":24,"page_count":80,"result":null,"error":null}"#.utf8))
        #expect(r.status == "running" && r.pagesDone == 24 && r.pageCount == 80 && r.progress.contains("17–24"))
    }

    @Test func decodesDoneWithSubPage() throws {
        let j = #"{"job_id":"dl_1","status":"done","progress":"Done","pages_done":80,"page_count":80,"result":{"lectures":[{"number":1,"title":"Lecture 1","start_page":1,"end_page":3,"start_y":0.0,"end_y":0.45,"confidence":0.94}],"page_count":80,"method":"vision"},"error":null}"#
        let r = try JSONCoding.decode(DetectLecturesJobStatusResponse.self, from: Data(j.utf8))
        let l = try #require(r.result?.lectures.first)
        #expect(r.result?.method == "vision" && l.endPage == 3)
        #expect(l.startY == 0.0 && l.endY == 0.45)
    }

    @Test func decodesError() throws {
        let j = #"{"job_id":"dl_1","status":"error","progress":"","pages_done":3,"page_count":80,"error":"Antigravity failed"}"#
        let r = try JSONCoding.decode(DetectLecturesJobStatusResponse.self, from: Data(j.utf8))
        #expect(r.status == "error" && r.error == "Antigravity failed" && r.result == nil)
    }
}
