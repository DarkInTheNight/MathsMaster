import Foundation

/// Pure edits on the library manifest (kept out of the UI layer so they can be unit-tested).
extension LibraryManifest {
    /// Adds a course, choosing a colour and a unique folder. Returns the new course.
    @discardableResult
    mutating func addCourse(name: String, term: TermName, lectures: Int? = nil, colour: CourseColour? = nil, startYear: Int? = nil, part: TriposPart? = nil) -> Course {
        let chosen = startYear.flatMap { ensureYear(startYear: $0) }
        guard let year = chosen ?? currentYear else {
            preconditionFailure("A library always has at least one academic year")
        }
        var folder = LibraryLayout.courseFolder(for: name)
        var suffix = 2
        while courses.contains(where: { $0.folder.lowercased() == folder.lowercased() }) {
            folder = LibraryLayout.courseFolder(for: "\(name) \(suffix)")
            suffix += 1
        }
        let course = Course(
            id: UUID(),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            yearID: year.id,
            term: term,
            colour: colour ?? CourseColour.next(after: courses.filter { !$0.archived }.map(\.colour)),
            folder: folder,
            lectures: lectures,
            order: (courses.filter { $0.term == term }.map(\.order).max() ?? -1) + 1,
            part: part ?? CourseTemplate.template(named: name)?.part
        )
        courses.append(course)
        return course
    }

    /// True if the academic year starting in `startYear` already holds a (not archived) course for `template`.
    /// A course of the same name in another year doesn't count: each year has its own copy.
    func hasCourse(matching template: CourseTemplate, startYear: Int) -> Bool {
        courses.contains { c in
            !c.archived && template.matches(courseName: c.name) && year(id: c.yearID)?.startYear == startYear
        }
    }

    /// Adds each template that `startYear` doesn't hold yet. Returns the courses added, in order.
    @discardableResult
    mutating func addCourses(from templates: [CourseTemplate], startYear: Int) -> [Course] {
        var added: [Course] = []
        for t in templates where !hasCourse(matching: t, startYear: startYear) {
            added.append(addCourse(name: t.name, term: t.term, lectures: t.lectures, startYear: startYear, part: t.part))
        }
        return added
    }

    mutating func updateCourse(_ course: Course) {
        guard let i = courses.firstIndex(where: { $0.id == course.id }) else { return }
        courses[i] = course
    }
}

// MARK: Deleting and restoring courses

extension LibraryManifest {
    /// Takes a course out of the library (its folder is moved to Recently Deleted by the caller).
    /// Returns the removed course, or nil if there is none with that id.
    @discardableResult
    mutating func removeCourse(_ id: UUID) -> Course? {
        guard let i = courses.firstIndex(where: { $0.id == id }) else { return nil }
        return courses.remove(at: i)
    }

    /// Puts a deleted course back, at `folder` (the folder it was restored to, which may differ from the old one
    /// if that name was taken). No-op if a course with that id is already there.
    /// A course whose academic year no longer exists is moved to the current year.
    @discardableResult
    mutating func restoreCourse(_ course: Course, folder: String) -> Course? {
        guard !courses.contains(where: { $0.id == course.id }) else { return nil }
        var restored = course
        restored.folder = folder
        if year(id: restored.yearID) == nil, let current = currentYear { restored.yearID = current.id }
        courses.append(restored)
        return restored
    }
}
