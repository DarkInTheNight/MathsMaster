import Foundation
import Testing
@testable import MathsMasterCore

struct DetectLecturesTests {
    static let t0 = Date(timeIntervalSince1970: 1_793_523_600)

    @Test func decodesResponse() throws {
        let json = """
        {"lectures":[{"number":1,"title":"Lecture 1: Introduction & Postulates","start_page":1,"end_page":4,"confidence":0.95},
                     {"number":2,"title":"Lecture 2","start_page":5,"end_page":64}],
         "page_count":64,"method":"vision"}
        """
        let r = try JSONCoding.decode(DetectedLecturesResponse.self, from: Data(json.utf8))
        #expect(r.pageCount == 64)
        #expect(r.method == "vision")
        #expect(r.lectures.count == 2)
        #expect(r.lectures[0].startPage == 1 && r.lectures[0].endPage == 4)
        #expect(r.lectures[0].confidence == 0.95)
        #expect(r.lectures[1].confidence == nil)
    }

    @Test func convertsAndNormalises() {
        let d = [DetectedLecture(number: 2, title: "B", startPage: 5, endPage: 99),
                 DetectedLecture(number: 1, title: "A", startPage: 0, endPage: 3)]
        let s = LectureLogic.sections(from: d, totalPages: 10)
        #expect(s.map(\.number) == [1, 2])
        #expect(s[0].startPage == 1 && s[0].endPage == 4)
        #expect(s[1].startPage == 5 && s[1].endPage == 10)
    }

    @Test func rerunKeepsCardStamps() {
        let old = LectureSection(number: 1, title: "Old", startPage: 1, endPage: 6, cardsGeneratedAt: Self.t0)
        let d = [DetectedLecture(number: 1, title: "Lecture 1: New", startPage: 1, endPage: 4),
                 DetectedLecture(number: 2, title: "Lecture 2", startPage: 5, endPage: 8)]
        let s = LectureLogic.sections(from: d, totalPages: 8, merging: [old])
        #expect(s[0].cardsGeneratedAt == Self.t0)
        #expect(s[0].id == old.id)
        #expect(s[0].title == "Lecture 1: New")
        #expect(s[1].cardsGeneratedAt == nil)
    }
}
