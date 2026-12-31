"""Offline contract checks for the free fork's source, legal and release links."""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]
SOURCE_URL = "https://github.com/829304/Yuedu-reader"
RELEASES_URL = SOURCE_URL + "/releases"
ISSUES_URL = SOURCE_URL + "/issues"


class LegalLinksContractTest(unittest.TestCase):
    def read(self, path):
        return (ROOT / path).read_text(encoding="utf-8")

    def test_about_screen_uses_fork_local_legal_pages_and_source(self):
        brand = self.read("Modules/Features/Settings/AboutBrandConfig.swift")
        support = self.read("Modules/Features/Settings/AboutSupportView.swift")

        self.assertIn('static let sourceCodeURL = URL(string: "https://github.com/829304/Yuedu-reader")', brand)
        self.assertIn("static let usesInAppLegalDocuments = true", brand)
        self.assertIn("AboutLegalDocumentView(document: .privacy)", support)
        self.assertIn("AboutLegalDocumentView(document: .terms)", support)
        self.assertIn('AboutBrandConfig.showsUpstreamContactChannels', support)

    def test_in_app_legal_documents_match_the_free_edition(self):
        brand = self.read("Modules/Features/Settings/AboutBrandConfig.swift")

        self.assertIn("不含應用內購買或訂閱限制", brand)
        self.assertIn("本應用不營運獨立的帳號、雲端書庫或同步伺服器", brand)
        self.assertIn("所有核心閱讀、書架管理、主題自訂與備份功能均免費開放", brand)
        self.assertIn("MPL-2.0", brand)

    def test_readmes_point_to_this_fork_and_its_releases(self):
        for path in ("README.md", "README.zh-Hans.md", "README.zh-Hant.md"):
            with self.subTest(readme=path):
                text = self.read(path)
                self.assertIn(SOURCE_URL + ".git", text)
                self.assertIn(RELEASES_URL, text)
                self.assertNotIn("CHANG-JUI-LIN/Yuedu-reader.git", text)
                self.assertNotIn("apps.apple.com/app/id6772972358", text)
                self.assertNotIn("testflight.apple.com", text)

    def test_legal_pages_do_not_claim_removed_services_or_template_paths(self):
        for path in ("privacy.md", "terms.md"):
            with self.subTest(page=path):
                text = self.read(path)
                self.assertIn(ISSUES_URL, text)
                self.assertNotIn("{{ site.baseurl }}", text)
                self.assertNotIn("r3212239269@gmail.com", text)
                self.assertNotIn("CHANG-JUI-LIN/Yuedu-reader/issues", text)
                self.assertIn("iCloud", text)
                self.assertIn("WebDAV", text)

    def test_licensing_doc_points_releases_to_this_fork(self):
        licensing = self.read("LICENSING.md")
        self.assertIn(RELEASES_URL, licensing)
        self.assertNotIn("https://github.com/CHANG-JUI-LIN/Yuedu-reader/releases", licensing)


if __name__ == "__main__":
    unittest.main(verbosity=2)
