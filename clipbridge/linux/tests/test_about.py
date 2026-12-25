from clipbridge import about


def test_newest_version():
    refs = '[{"ref":"refs/tags/clipbridge-v0.5.0"},{"ref":"refs/tags/clipbridge-v0.10.1"},{"ref":"refs/tags/clipbridge-v0.9.9"},{"ref":"refs/tags/clipbridge-vnext"}]'
    assert about.newest(refs) == "0.10.1"
    assert about.newest("[]") is None


def test_about_page_names_this_app():
    assert about.version()[0].isdigit()
    assert "app=ClipBridge" in about.about_url() and about.about_url().endswith("v=" + about.version())
