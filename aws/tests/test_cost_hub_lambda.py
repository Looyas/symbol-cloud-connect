"""Runs the inline Cost Optimization Hub enrolment function (the ZipFile source, as
deployed) against fake AWS clients and a fake response URL. No AWS account is used."""
import importlib.util
import json

import pytest

pytest.importorskip("boto3")

ACCOUNT = "111122223333"


class FakeClientError(Exception):
    def __init__(self, code):
        super().__init__(code)
        self.response = {"Error": {"Code": code, "Message": "fake"}}


class Aws:
    """Both clients. ``enrolled``: the current items; ``org``: the management account id, an
    error code, or None; ``update``: error codes raised by successive opt-in calls."""

    def __init__(self, enrolled=(), org=ACCOUNT, update=()):
        self.enrolled, self.org, self.update, self.calls = list(enrolled), org, list(update), []

    def client(self, service, region_name=None, config=None):
        assert region_name == "us-east-1"
        assert service in ("cost-optimization-hub", "organizations")
        return self

    def list_enrollment_statuses(self, **kwargs):
        if not kwargs:
            return {"items": [], "nextToken": "2"}
        return {"items": self.enrolled}

    def describe_organization(self):
        if self.org.endswith("Exception"):
            raise FakeClientError(self.org)
        return {"Organization": {"MasterAccountId": self.org}}

    def update_enrollment_status(self, **kwargs):
        self.calls.append(kwargs)
        if self.update:
            raise FakeClientError(self.update.pop(0))
        return {"status": "Active"}


@pytest.fixture
def run(stack, tmp_path, monkeypatch):
    source = stack["Resources"]["CostHubEnrolmentFunction"]["Properties"]["Code"]["ZipFile"]
    path = tmp_path / "index.py"
    path.write_text(source, encoding="utf-8")
    spec = importlib.util.spec_from_file_location("symbol_cost_hub_index", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    sent = []

    class Response:
        status = 200

        def __enter__(self):
            return self

        def __exit__(self, *exc):
            return False

    def urlopen(request, timeout=None):
        assert request.get_method() == "PUT"
        sent.append(json.loads(request.data.decode("utf-8")))
        return Response()

    monkeypatch.setattr(module.urllib.request, "urlopen", urlopen)
    monkeypatch.setattr(module.time, "sleep", lambda seconds: None)

    def _run(aws, request_type="Create"):
        monkeypatch.setattr(module.boto3, "client", aws.client)
        module.handler({
            "RequestType": request_type, "ResponseURL": "https://example.invalid/presigned",
            "StackId": "s", "RequestId": "r-1", "LogicalResourceId": "CostHubEnrolment",
            "ResourceProperties": {"AccountId": ACCOUNT}}, None)
        (response,) = sent
        assert response["Status"] == "SUCCESS"
        assert response["PhysicalResourceId"] == "symbol-cost-hub-enrolment"
        return response["Data"]
    return _run


@pytest.mark.parametrize("org,members,text", [
    (ACCOUNT, True, "turned on for the organisation"),
    ("999900001111", False, "turned on for this account"),
    ("AWSOrganizationsNotInUseException", False, "turned on for this account"),
])
def test_opts_in(run, org, members, text):
    aws = Aws(org=org)
    assert run(aws) == {"Status": text}
    assert aws.calls == [{"status": "Active", "includeMemberAccounts": members}]


def test_an_existing_enrolment_is_left_unchanged(run):
    aws = Aws(enrolled=[{"accountId": ACCOUNT, "status": "Active"}])
    assert run(aws, "Update") == {"Status": "already on, left unchanged"}
    assert aws.calls == []


def test_an_inactive_enrolment_is_turned_on(run):
    aws = Aws(enrolled=[{"accountId": ACCOUNT, "status": "Inactive"}])
    assert "turned on" in run(aws)["Status"]


def test_delete_never_opts_out(run):
    aws = Aws(enrolled=[{"accountId": ACCOUNT, "status": "Active"}])
    assert run(aws, "Delete") == {}
    assert aws.calls == []


def test_a_role_that_is_not_effective_yet_is_retried(run):
    aws = Aws(update=["AccessDeniedException", "AccessDeniedException"])
    assert run(aws) == {"Status": "turned on for the organisation"}
    assert len(aws.calls) == 3


def test_a_refusal_never_fails_the_stack(run):
    aws = Aws(update=["AccessDeniedException"] * 9)
    status = run(aws)["Status"]
    assert "not turned on (AccessDeniedException)" in status
    assert '"' not in status and "\\" not in status
    assert len(aws.calls) == 4
