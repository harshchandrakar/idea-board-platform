from ai import summarize


class _Client:
    def __init__(self, reply):
        self.reply = reply

    def ask(self, prompt):
        assert "diff" in prompt.lower()
        return self.reply


def test_empty_diff():
    assert summarize.summarize("", _Client("x")) == "No changes detected."


def test_no_client_is_graceful():
    assert "unavailable" in summarize.summarize("diff --git a b", None)


def test_summary_from_model():
    out = summarize.summarize("diff --git a/x b/x\n+hello", _Client("- added x"))
    assert out == "- added x"
