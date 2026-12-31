require "minitest/autorun"

class LicensingContractTest < Minitest::Test
  REPO_ROOT = File.expand_path("../..", __dir__)
  LAST_MIT_COMMIT = "87ffc527f5a9d1057591f448d402d07993af920f"
  FIRST_POLYFORM_COMMIT = "3144df7692d26c4a48ac58b9cdf597cc3e1c807f"
  SOURCE_URL = "https://github.com/829304/Yuedu-reader"
  RELEASES_URL = "#{SOURCE_URL}/releases"

  def test_current_license_is_mpl
    license = read("LICENSE")

    assert_includes license, "Mozilla Public License Version 2.0"
    assert_includes license, "Exhibit A - Source Code Form License Notice"
  end

  def test_preserves_the_historical_mit_notice
    notice = read("LICENSES/MIT.txt")

    assert_includes notice, "MIT License"
    assert_includes notice, "Copyright (c) 2025 yuedu contributors"
    assert_includes notice, "The above copyright notice and this permission notice"
  end

  def test_documents_the_exact_license_transition_boundaries
    licensing = read("LICENSING.md")

    assert_includes licensing, LAST_MIT_COMMIT
    assert_includes licensing, "LICENSES/MIT.txt"
    assert_includes licensing, FIRST_POLYFORM_COMMIT
    refute_includes licensing, "LAST_POLYFORM_COMMIT"
  end

  def test_about_screen_links_binary_recipients_to_source_and_license
    brand = read("Modules/Features/Settings/AboutBrandConfig.swift")
    support = read("Modules/Features/Settings/AboutSupportView.swift")
    licensing = read("LICENSING.md")

    assert_includes brand, "static let sourceCodeURL = URL(string: \"#{SOURCE_URL}\")"
    assert_includes brand, "static let usesInAppLegalDocuments = true"
    assert_includes brand, 'localized("原始碼與開源授權")'
    assert_includes brand, 'localized("本應用依 Mozilla Public License 2.0（MPL-2.0）授權釋出原始碼。'
    assert_includes support, "AboutBrandConfig.sourceCodeURL"
    assert_includes support, 'localized("原始碼與開源授權")'
    assert_includes support, 'localized("取得本版本對應原始碼與 MPL-2.0 授權")'
    assert_includes licensing, RELEASES_URL

    localization_paths.each do |path|
      strings = read(path)
      assert_includes strings, '"原始碼與開源授權"'
      assert_includes strings, '"取得本版本對應原始碼與 MPL-2.0 授權"'
    end
  end

  private

  def localization_paths
    %w[
      Resources/zh-Hant.lproj/Localizable.strings
      Resources/zh-Hans.lproj/Localizable.strings
      Resources/en.lproj/Localizable.strings
      Resources/ja.lproj/Localizable.strings
      Resources/ko.lproj/Localizable.strings
    ]
  end

  def read(path)
    File.read(File.join(REPO_ROOT, path), encoding: "UTF-8")
  end
end
