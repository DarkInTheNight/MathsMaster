"""Unit tests for tools/fetch-tripos-papers.py (Cambridge Tripos past-paper scraper & parser)."""

from __future__ import annotations

import importlib.util
from pathlib import Path

TOOL_PATH = Path(__file__).resolve().parents[2] / "tools" / "fetch-tripos-papers.py"


def _load_tool():
    spec = importlib.util.spec_from_file_location("fetch_tripos_papers", TOOL_PATH)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    import sys
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


def test_parse_index_links_handles_2018_to_2026_url_shapes():
    mod = _load_tool()
    sample_html = """
    <table>
      <tr>
        <th>2026</th>
        <td><a href="https://www.maths.cam.ac.uk/undergrad/pastpapers/mathematical-tripos-part-ia-examination-papers-2026">Part IA</a></td>
        <td><a href="https://www.maths.cam.ac.uk/undergrad/pastpapers/mathematical-tripos-part-ib-examination-papers-2026#overlay">Part IB</a></td>
        <td><a href="https://www.maths.cam.ac.uk/undergrad/pastpapers/mathematical-tripos-part-ii-examination-papers-2026">Part II</a></td>
      </tr>
      <tr>
        <th>2025</th>
        <td><a href="/undergrad/pastpapers/maths-ia/2025">Part IA</a></td>
        <td><a href="/undergrad/pastpapers/maths-ib/2025">Part IB</a></td>
        <td><a href="/undergrad/pastpapers/maths-ii/2025">Part II</a></td>
      </tr>
    </table>
    """
    links = mod.parse_index_links(sample_html)
    assert len(links) == 6
    assert {(l.year, l.part) for l in links} == {
        (2026, "IA"), (2026, "IB"), (2026, "II"),
        (2025, "IA"), (2025, "IB"), (2025, "II"),
    }
    # Fragment stripped cleanly.
    ib_2026 = next(l for l in links if l.year == 2026 and l.part == "IB")
    assert "#" not in ib_2026.url


def test_parse_paper_pdf_links_excludes_list_pdfs():
    mod = _load_tool()
    page_html = """
    <td><a href="https://www.maths.cam.ac.uk/undergrad/pastpapers/files/2026/Paperib_1_2026.pdf">PDF</a></td>
    <td><a href="https://www.maths.cam.ac.uk/undergrad/pastpapers/files/2026/Paperib_2_2026.pdf">PDF</a></td>
    <td><a href="https://www.maths.cam.ac.uk/undergrad/pastpapers/files/2026/Paperib_3_2026.pdf">PDF</a></td>
    <td><a href="https://www.maths.cam.ac.uk/undergrad/pastpapers/files/2026/Paperib_4_2026.pdf">PDF</a></td>
    <td><a href="https://www.maths.cam.ac.uk/undergrad/pastpapers/files/2026/List_IB%20-compressed.pdf">PDF</a></td>
    """
    pdfs = mod.parse_paper_pdf_links(page_html, year=2026, part="IB", base_url="https://www.maths.cam.ac.uk/undergrad/pastpapers/")
    assert [p.paper_number for p in pdfs] == [1, 2, 3, 4]
    assert all("list" not in p.url.lower() for p in pdfs)


def test_course_matching_aliases_part_disambiguation_and_joint_questions():
    mod = _load_tool()

    assert mod.match_courses("Analysis and Topology", "IB")[:2] == ("Analysis II", ["Analysis II"])
    assert mod.match_courses("Metric and Topological Spaces", "IB")[:2] == ("Topological Spaces", ["Topological Spaces"])
    assert mod.match_courses("Algebra and Geometry", "IA")[:2] == ("Groups", ["Groups"])
    assert mod.match_courses("Coding & Cryptography", "II")[:2] == ("Coding and Cryptography", ["Coding and Cryptography"])
    assert mod.match_courses("Automata & Formal Languages", "II")[:2] == ("Automata and Formal Languages", ["Automata and Formal Languages"])

    # Part IB vs Part II disambiguation for Numerical Analysis and Fluid Dynamics.
    assert mod.match_courses("Numerical Analysis", "IB")[:2] == ("Numerical Analysis", ["Numerical Analysis"])
    assert mod.match_courses("Numerical Analysis", "II")[:2] == ("Numerical Analysis (Part II)", ["Numerical Analysis (Part II)"])
    assert mod.match_courses("Fluid Dynamics", "IB")[:2] == ("Fluid Dynamics", ["Fluid Dynamics"])
    assert mod.match_courses("Fluid Dynamics", "II")[:2] == ("Fluid Dynamics II", ["Fluid Dynamics II"])
    assert mod.match_courses("Groups Rings and Modules", "IB")[:2] == ("Groups, Rings and Modules", ["Groups, Rings and Modules"])
    assert mod.match_courses("Application of Quantum Mechanics", "II")[:2] == ("Applications of Quantum Mechanics", ["Applications of Quantum Mechanics"])

    # Joint Complex Analysis OR Complex Methods question matches both official courses.
    primary, courses, known = mod.match_courses("Complex Analysis OR Complex Methods", "IB")
    assert known is True
    assert primary == "Complex Analysis"
    assert courses == ["Complex Analysis", "Complex Methods"]


def test_parse_paper_questions_extracts_sections_ranges_snippets_and_ignores_math_lines():
    mod = _load_tool()
    pages = [
        # Page 1: Cover page
        "MAT1\nMATHEMATICAL TRIPOS Part IB\nPAPER 1\nBefore you begin read these instructions carefully\n",
        # Page 2: Section I with matrix/piecewise lines that begin with digits
        (
            "2\nSECTION I\n"
            "1F Linear Algebra\n"
            "Define a matrix with entries\n"
            "2 i = j,\n"
            "0 otherwise.\n"
            "Show that the matrix is invertible.\n"
            "2 Complex Analysis OR Complex Methods\n"
            "Evaluate the contour integral around the unit circle.\n"
            "Part IB, Paper 1 [TURN OVER]\n"
        ),
        # Page 3: Continuation of Q2 + Section II
        (
            "3\n"
            "Hence deduce the value of the real integral.\n"
            "SECTION II\n"
            "10G Analysis and Topology\n"
            "State and prove the Heine-Borel theorem for compact subsets of R^n.\n"
            "11E Groups, Rings and Modules\n"
            "Prove Gauss's Lemma for primitive polynomials.\n"
            "END OF PAPER\n"
        ),
    ]
    qs = mod.parse_paper_questions(
        pages,
        year=2025,
        part="IB",
        paper_number=1,
        pdf_rel_path="Part IB/Part_IB_2025_Paper_1.pdf",
        source_url="https://example.invalid/paperib_1_2025.pdf",
        mock_locked=True,
    )
    assert len(qs) == 4

    q1, q2, q10, q11 = qs
    assert q1["id"] == "IB-2025-P1-Q1F"
    assert q1["section"] == "Section I" and q1["questionType"] == "Short"
    assert q1["course"] == "Linear Algebra"
    assert q1["pageStart"] == 2 and q1["pageEnd"] == 2
    assert "invertible" in q1["snippet"]
    assert q1["mockLocked"] is True

    assert q2["questionNumber"] == 2 and q2["questionLabel"] == "2"
    assert q2["courses"] == ["Complex Analysis", "Complex Methods"]
    assert q2["pageStart"] == 2 and q2["pageEnd"] == 3
    assert "real integral" in q2["snippet"]
    assert "TURN OVER" not in q2["snippet"]

    assert q10["section"] == "Section II" and q10["questionType"] == "Long"
    assert q10["questionLabel"] == "10G"
    assert q10["course"] == "Analysis II"
    assert q10["rawCourseTitle"] == "Analysis and Topology"
    assert q10["pageStart"] == 3 and q10["pageEnd"] == 3

    assert q11["questionLabel"] == "11E"
    assert q11["course"] == "Groups, Rings and Modules"


    # Unicode ligature (ﬀ in older Cambridge LaTeX PDFs) normalizes cleanly.
    lig_qs = mod.parse_paper_questions(
        ["Cover", "2\nSECTION I\n1B Di\ufb00erential Equations\nSolve y'' + y = 0.\n"],
        year=2018,
        part="IA",
        paper_number=2,
        pdf_rel_path="Part IA/Part_IA_2018_Paper_2.pdf",
        source_url="https://example.invalid/paperia_2_2018.pdf",
        mock_locked=False,
    )
    assert len(lig_qs) == 1
    assert lig_qs[0]["course"] == "Differential Equations"
    assert lig_qs[0]["mockLocked"] is False


def test_parse_year_spec_and_filename_format():
    mod = _load_tool()
    avail = [2015, 2016, 2017, 2018, 2019, 2020, 2021, 2022, 2023, 2024, 2025, 2026]
    assert mod.parse_year_spec(None, avail) == [2018, 2019, 2020, 2021, 2022, 2023, 2024, 2025, 2026]
    assert mod.parse_year_spec("2020-2022,2025", avail) == [2020, 2021, 2022, 2025]
    assert mod.pdf_rel_path_for("IB", 2025, 3) == "Part IB/Part_IB_2025_Paper_3.pdf"
    # Default mock lock covers 2024, 2025, 2026 (year >= 2024).
    assert mod.default_mock_lock_years(avail) == {2024, 2025, 2026}
    assert mod.default_mock_lock_years([2018, 2023]) == set()
