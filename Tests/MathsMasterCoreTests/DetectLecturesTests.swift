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

struct LectureCropTests {
    @Test func oldLectureSectionDecodesWholePage() throws {
        let json = #"{"number":3,"startPage":5,"endPage":8}"#
        let s = try JSONCoding.decode(LectureSection.self, from: Data(json.utf8))
        #expect(s.startY == nil && s.endY == nil)
        #expect(s.effectiveStartY == 0 && s.effectiveEndY == 1)
        #expect(!s.hasSubPageCrop)
    }

    @Test func lectureSectionRoundTripsYs() throws {
        let s = LectureSection(number: 1, startPage: 2, endPage: 4, startY: 0.44, endY: 0.62)
        let back = try JSONCoding.decode(LectureSection.self, from: try JSONCoding.encode(s))
        #expect(back.startY == 0.44 && back.endY == 0.62)
        #expect(back.pageRangeLabel == "p. 2 (44%) – p. 4 (62%)")
    }

    @Test func detectedLectureDecodesSnakeAndCamel() throws {
        let json = """
        {"lectures":[{"number":5,"start_page":12,"end_page":15,"start_y":0.44,"end_y":0.62},
                     {"number":6,"start_page":15,"end_page":16,"startY":0.7,"endY":null},
                     {"number":7,"start_page":17,"end_page":18}],"page_count":18,"method":"hybrid"}
        """
        let r = try JSONCoding.decode(DetectedLecturesResponse.self, from: Data(json.utf8))
        #expect(r.lectures[0].startY == 0.44 && r.lectures[0].endY == 0.62)
        #expect(r.lectures[1].startY == 0.7 && r.lectures[1].endY == nil)
        #expect(r.lectures[2].startY == nil && r.lectures[2].endY == nil)
    }

    @Test func midPageBoundaryIsSharedPage() {
        let d = [DetectedLecture(number: 1, title: "A", startPage: 1, endPage: 4, startY: 0, endY: 0.4),
                 DetectedLecture(number: 2, title: "B", startPage: 4, endPage: 8, startY: 0.42, endY: 1)]
        let s = LectureLogic.sections(from: d, totalPages: 8)
        #expect(s[0].endPage == 4 && s[0].effectiveEndY == 0.4)
        #expect(s[1].startPage == 4 && s[1].effectiveStartY == 0.42)
        #expect(s[0].verticalSlice(forPage: 4).bottom == 0.4)
        #expect(s[1].verticalSlice(forPage: 4).top == 0.42)
    }

    @Test func topOfPageStartEndsPreviousOnPriorPage() {
        let d = [DetectedLecture(number: 1, title: "A", startPage: 1, endPage: 4),
                 DetectedLecture(number: 2, title: "B", startPage: 5, endPage: 8, startY: 0.03)]
        let s = LectureLogic.sections(from: d, totalPages: 8)
        #expect(s[0].endPage == 4 && s[0].effectiveEndY == 1)
    }

    @Test func verticalSlices() {
        let same = LectureSection(number: 1, startPage: 3, endPage: 3, startY: 0.2, endY: 0.6)
        #expect(same.verticalSlice(forPage: 3) == (0.2, 0.6))
        let l = LectureSection(number: 2, startPage: 3, endPage: 6, startY: 0.44, endY: 0.62)
        #expect(l.verticalSlice(forPage: 3) == (0.44, 1.0))
        #expect(l.verticalSlice(forPage: 4) == (0.0, 1.0))
        #expect(l.verticalSlice(forPage: 6) == (0.0, 0.62))
        let whole = LectureSection(number: 3, startPage: 1, endPage: 2)
        #expect(whole.verticalSlice(forPage: 1) == (0.0, 1.0))
        #expect(whole.verticalSlice(forPage: 2) == (0.0, 1.0))
    }
}
