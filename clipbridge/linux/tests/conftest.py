import pytest


@pytest.hookimpl(tryfirst=True, hookwrapper=True)
def pytest_runtest_makereport(item, call):
    """Keeps each phase's result on the test, so a fixture can print the engines' logs when a test failed."""
    out = yield
    r = out.get_result()
    setattr(item, "rep_" + r.when, r)
