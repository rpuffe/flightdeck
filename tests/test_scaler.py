import datetime
import importlib.util
import json
import os
import pathlib
import sys
import types
import unittest
from unittest.mock import MagicMock, patch


ROOT = pathlib.Path(__file__).resolve().parents[1]
SCALER_PATH = ROOT / "bootstrap" / "lambda" / "scaler.py"

os.environ.setdefault("CLUSTER", "flightdeck")
os.environ.setdefault("APP_DOMAIN", "fd.example.com")
os.environ.setdefault("IDLE_SLEEP_MINUTES", "30")

_clients = {"ecs": MagicMock(), "elbv2": MagicMock(), "cloudwatch": MagicMock()}
sys.modules.setdefault(
    "boto3",
    types.SimpleNamespace(client=lambda service: _clients[service]),
)

spec = importlib.util.spec_from_file_location("flightdeck_scaler", SCALER_PATH)
scaler = importlib.util.module_from_spec(spec)
spec.loader.exec_module(scaler)


class FakePaginator:
    def __init__(self, pages):
        self.pages = pages

    def paginate(self, **kwargs):
        self.kwargs = kwargs
        return self.pages


class ScalerTests(unittest.TestCase):
    def setUp(self):
        scaler.ecs = MagicMock()
        scaler.elbv2 = MagicMock()
        scaler.cloudwatch = MagicMock()

    def test_lists_and_describes_services_in_ten_item_chunks(self):
        arns = [f"arn:aws:ecs:region:account:service/flightdeck/app-{index}" for index in range(12)]
        paginator = FakePaginator([{"serviceArns": arns[:7]}, {"serviceArns": arns[7:]}])
        scaler.ecs.get_paginator.return_value = paginator

        def describe_services(*, cluster, services):
            return {
                "services": [
                    {
                        "serviceName": arn.rsplit("/", 1)[-1],
                        "desiredCount": 1,
                        "runningCount": 1,
                    }
                    for arn in services
                ]
            }

        scaler.ecs.describe_services.side_effect = describe_services

        services = scaler._list_cluster_services()

        self.assertEqual(12, len(services))
        self.assertEqual({"cluster": "flightdeck"}, paginator.kwargs)
        self.assertEqual(2, scaler.ecs.describe_services.call_count)
        self.assertEqual(10, len(scaler.ecs.describe_services.call_args_list[0].kwargs["services"]))
        self.assertEqual(2, len(scaler.ecs.describe_services.call_args_list[1].kwargs["services"]))

    def test_action_event_returns_error_when_any_service_fails(self):
        with (
            patch.object(scaler, "_start_service", side_effect=["ok", "error: denied"]),
            patch("builtins.print") as log,
        ):
            response = scaler._handle_action_event(
                {"action": "start", "services": ["good", "bad"]}
            )

        self.assertEqual("error", response["status"])
        self.assertEqual({"good": "ok", "bad": "error: denied"}, response["results"])
        result_log = json.loads(log.call_args_list[-1].args[0])
        self.assertEqual("action_result", result_log["event_type"])
        self.assertEqual("error", result_log["status"])
        self.assertEqual(response["results"], result_log["results"])

    def test_action_event_validates_shape(self):
        missing = scaler._handle_action_event({"action": "stop"})
        unknown = scaler._handle_action_event({"action": "destroy-all"})

        self.assertEqual("error", missing["status"])
        self.assertEqual("ignored", unknown["status"])

    def test_index_escapes_service_names(self):
        with (
            patch.object(
                scaler,
                "_list_cluster_services",
                return_value={"<script>": {"desired": 0, "running": 0}},
            ),
            patch.object(scaler, "_derive_service_state", return_value="asleep"),
        ):
            response = scaler._index_response()

        self.assertEqual(200, response["statusCode"])
        self.assertNotIn("<script>", response["body"])
        self.assertIn("&lt;script&gt;", response["body"])

    def test_unknown_wake_service_is_escaped(self):
        with patch.object(scaler, "_list_cluster_services", return_value={}):
            response = scaler._wake_response("<img src=x onerror=alert(1)>")

        self.assertEqual(404, response["statusCode"])
        self.assertNotIn("<img", response["body"])
        self.assertIn("&lt;img", response["body"])

    def test_wake_starts_sleeping_service_and_polls_until_healthy(self):
        with (
            patch.object(
                scaler,
                "_list_cluster_services",
                return_value={"demo": {"desired": 0, "running": 0}},
            ),
            patch.object(scaler, "_set_desired_count") as set_count,
            patch.object(scaler, "_target_group_arn_by_name", return_value="tg"),
            patch.object(scaler, "_target_group_healthy", return_value=False),
        ):
            response = scaler._wake_response("demo")

        set_count.assert_called_once_with("demo", 1)
        self.assertIn('content="6;url=?svc=demo"', response["body"])

    def test_public_endpoint_rejects_stop_actions(self):
        response = scaler._handle_wake_host(
            {"path": "/", "queryStringParameters": {"action": "stop-all"}}
        )

        self.assertEqual(400, response["statusCode"])
        self.assertIn("only starts services", response["body"])

    def test_alb_handler_accepts_only_wake_host(self):
        wake_event = {
            "headers": {"host": "wake.fd.example.com:443"},
            "queryStringParameters": None,
        }
        with patch.object(scaler, "_index_response", return_value={"statusCode": 200}):
            self.assertEqual(200, scaler._handle_alb_event(wake_event)["statusCode"])

        other_event = {"headers": {"Host": "demo.fd.example.com"}}
        self.assertEqual(404, scaler._handle_alb_event(other_event)["statusCode"])

    def _visit(self, info, health, **event):
        """One ALB request to the own host of an opted-in app named demo."""
        rule = {
            "RuleArn": "rule/demo",
            "Conditions": [{"Field": "host-header", "HostHeaderConfig": {"Values": ["demo.fd.example.com"]}}],
            "Actions": [
                {
                    "Type": "forward",
                    "ForwardConfig": {
                        "TargetGroups": [
                            {"TargetGroupArn": "tg/scaler", "Weight": 1},
                            {"TargetGroupArn": "tg/demo", "Weight": 0},
                        ]
                    },
                }
            ],
        }
        scaler.elbv2.get_paginator.return_value = FakePaginator([{"Rules": [rule]}])
        scaler.elbv2.describe_target_groups.return_value = {"TargetGroups": [{"TargetGroupArn": "tg/demo"}]}
        scaler.elbv2.describe_target_health.return_value = {
            "TargetHealthDescriptions": [{"TargetHealth": {"State": state}} for state in health]
        }
        with (
            patch.object(scaler, "AUTO_WAKE_SERVICES", frozenset({"demo"})),
            patch.object(scaler, "SCALER_TG_ARN", "tg/scaler"),
            patch.object(scaler, "_list_cluster_services", return_value={"demo": info}),
        ):
            return scaler.lambda_handler(
                {
                    "requestContext": {"elb": {}},
                    "httpMethod": "GET",
                    "headers": {"host": "demo.fd.example.com", "accept": "text/html,*/*"},
                    **event,
                },
                None,
            )

    def test_page_visit_starts_a_sleeping_app_and_reloads_the_same_address(self):
        response = self._visit({"desired": 0, "running": 0}, [])

        scaler.ecs.update_service.assert_called_once_with(cluster="flightdeck", service="demo", desiredCount=1)
        scaler.elbv2.modify_rule.assert_not_called()
        self.assertEqual(503, response["statusCode"])
        # No URL: naming one would drop the visitor's #fragment. A bare meta
        # refresh never reloads an address that has one, so script comes first.
        self.assertIn("location.reload()", response["body"])
        self.assertRegex(response["body"], r'<noscript><meta http-equiv="refresh" content="\d+">')

    def test_non_page_requests_get_a_plain_503_and_start_nothing(self):
        for event in (
            {"headers": {"host": "demo.fd.example.com", "accept": "*/*"}},
            {"headers": {"host": "demo.fd.example.com"}},
            {"httpMethod": "POST"},
            {"httpMethod": "HEAD"},
        ):
            with self.subTest(event=event):
                response = self._visit({"desired": 0, "running": 0}, [], **event)
                self.assertEqual(503, response["statusCode"])
                self.assertNotIn("refresh", response["body"])
        scaler.ecs.update_service.assert_not_called()

    def test_any_request_routes_a_healthy_app_back(self):
        for accept in ("text/html", "*/*"):
            with self.subTest(accept=accept):
                scaler.elbv2.modify_rule.reset_mock()
                response = self._visit(
                    {"desired": 1, "running": 1},
                    ["draining", "healthy"],
                    headers={"host": "demo.fd.example.com", "accept": accept},
                )
                self.assertEqual(503, response["statusCode"])
                scaler.elbv2.modify_rule.assert_called_once_with(
                    RuleArn="rule/demo", Actions=[{"Type": "forward", "TargetGroupArn": "tg/demo"}]
                )

    def test_page_keeps_reloading_when_aws_calls_fail(self):
        scaler.ecs.update_service.side_effect = RuntimeError("throttled")
        response = self._visit({"desired": 0, "running": 0}, [])

        self.assertEqual(503, response["statusCode"])
        self.assertIn('http-equiv="refresh"', response["body"])

    def test_sleep_idle_stops_only_the_truly_idle_service(self):
        now = datetime.datetime(2024, 1, 1, 12, 0, 0, tzinfo=datetime.timezone.utc)
        dims = {
            "active": ("targetgroup/flightdeck-active/1", "app/flightdeck/1"),
            "idle": ("targetgroup/flightdeck-idle/1", "app/flightdeck/1"),
            "no-tasks": ("targetgroup/flightdeck-no-tasks/1", "app/flightdeck/1"),
            "warm": ("targetgroup/flightdeck-warm/1", "app/flightdeck/1"),
        }
        newest_by_name = {
            "idle": now - datetime.timedelta(minutes=60),
            "no-tasks": None,
            "warm": now - datetime.timedelta(minutes=5),
        }

        with (
            patch.object(
                scaler,
                "_list_cluster_services",
                return_value={
                    name: {"desired": 1}
                    for name in ("active", "idle", "no-target-group", "no-tasks", "warm")
                },
            ),
            patch.object(scaler, "_target_groups_by_service", return_value=dims) as tgs,
            patch.object(
                scaler,
                "_request_counts",
                return_value={"active": 5, "idle": 0, "no-tasks": 0, "warm": 0},
            ),
            patch.object(
                scaler,
                "_newest_task_created_at",
                side_effect=lambda name: newest_by_name[name],
            ),
            patch.object(scaler, "_stop_service", return_value="ok") as stop,
            patch("builtins.print") as log,
        ):
            response = scaler._handle_sleep_idle(now=now)

        tgs.assert_called_once_with(["active", "idle", "no-target-group", "no-tasks", "warm"])
        self.assertEqual(
            {
                "active": "active",
                "idle": "ok",
                "no-target-group": "no-target-group",
                "no-tasks": "no-tasks",
                "warm": "warm",
            },
            response["results"],
        )
        stop.assert_called_once_with("idle")
        result_log = json.loads(log.call_args_list[-1].args[0])
        self.assertEqual("action_result", result_log["event_type"])
        self.assertEqual("sleep-idle", result_log["action"])

    def test_sleep_idle_repairs_the_rule_of_a_sleeping_app_a_stop_left_behind(self):
        def rule(svc):
            return {
                "RuleArn": f"rule/{svc}",
                "Conditions": [
                    {"Field": "host-header", "HostHeaderConfig": {"Values": [f"{svc}.fd.example.com"]}}
                ],
                "Actions": [
                    {
                        "Type": "forward",
                        "ForwardConfig": {"TargetGroups": [{"TargetGroupArn": f"tg/{svc}", "Weight": 1}]},
                    }
                ],
            }

        scaler.elbv2.get_paginator.return_value = FakePaginator([{"Rules": [rule("demo"), rule("other")]}])
        scaler.elbv2.describe_target_groups.return_value = {"TargetGroups": [{"TargetGroupArn": "tg/demo"}]}
        asleep = {"desired": 0, "running": 0}
        with (
            patch.object(scaler, "AUTO_WAKE_SERVICES", frozenset({"demo"})),
            patch.object(scaler, "SCALER_TG_ARN", "tg/scaler"),
            patch.object(scaler, "_list_cluster_services", return_value={"demo": asleep, "other": asleep}),
            patch.object(scaler, "_request_counts", return_value={}),
        ):
            response = scaler._handle_sleep_idle()

        self.assertEqual("ok", response["status"])
        scaler.elbv2.modify_rule.assert_called_once()
        call = scaler.elbv2.modify_rule.call_args.kwargs
        self.assertEqual("rule/demo", call["RuleArn"])
        self.assertEqual(
            [{"TargetGroupArn": "tg/scaler", "Weight": 1}, {"TargetGroupArn": "tg/demo", "Weight": 0}],
            call["Actions"][0]["ForwardConfig"]["TargetGroups"],
        )

    def test_sleep_idle_is_ignored_when_disabled(self):
        with (
            patch.object(scaler, "IDLE_SLEEP_MINUTES", 0),
            patch.object(scaler, "_list_cluster_services") as list_services,
        ):
            response = scaler._handle_sleep_idle()

        self.assertEqual("ignored", response["status"])
        list_services.assert_not_called()

    def test_target_groups_by_service_maps_dimensions_and_skips_detached(self):
        scaler.elbv2.describe_target_groups.return_value = {
            "TargetGroups": [
                {
                    "TargetGroupName": "flightdeck-golf",
                    "TargetGroupArn": "arn:aws:elasticloadbalancing:us-east-1:123:targetgroup/flightdeck-golf/abc",
                    "LoadBalancerArns": [
                        "arn:aws:elasticloadbalancing:us-east-1:123:loadbalancer/app/flightdeck/def"
                    ],
                },
                {
                    "TargetGroupName": "flightdeck-detached",
                    "TargetGroupArn": "arn:aws:elasticloadbalancing:us-east-1:123:targetgroup/flightdeck-detached/xyz",
                    "LoadBalancerArns": [],
                },
            ]
        }

        result = scaler._target_groups_by_service(["golf", "detached"])

        self.assertEqual(
            {"golf": ("targetgroup/flightdeck-golf/abc", "app/flightdeck/def")}, result
        )

    def test_target_groups_by_service_falls_back_to_single_lookups(self):
        scaler.elbv2.describe_target_groups.side_effect = [
            RuntimeError("batch describe failed"),
            {
                "TargetGroups": [
                    {
                        "TargetGroupName": "flightdeck-a",
                        "TargetGroupArn": "arn:aws:elasticloadbalancing:us-east-1:123:targetgroup/flightdeck-a/1",
                        "LoadBalancerArns": [
                            "arn:aws:elasticloadbalancing:us-east-1:123:loadbalancer/app/flightdeck/1"
                        ],
                    }
                ]
            },
            RuntimeError("no such target group: b"),
        ]

        result = scaler._target_groups_by_service(["a", "b"])

        self.assertEqual({"a": ("targetgroup/flightdeck-a/1", "app/flightdeck/1")}, result)

    def test_request_counts_builds_one_query_per_service_and_sums_values(self):
        dims = {
            "golf": ("targetgroup/flightdeck-golf/abc", "app/flightdeck/def"),
            "beta": ("targetgroup/flightdeck-beta/xyz", "app/flightdeck/def"),
        }
        start = datetime.datetime(2024, 1, 1, 11, 50, tzinfo=datetime.timezone.utc)
        end = datetime.datetime(2024, 1, 1, 12, 0, tzinfo=datetime.timezone.utc)
        scaler.cloudwatch.get_metric_data.return_value = {
            "MetricDataResults": [
                {"Id": "q0", "Values": [3, 4]},
                {"Id": "q1"},
            ]
        }

        result = scaler._request_counts(dims, start, end)

        self.assertEqual({"beta": 7, "golf": 0}, result)
        queries = scaler.cloudwatch.get_metric_data.call_args.kwargs["MetricDataQueries"]
        self.assertEqual(2, len(queries))
        for query in queries:
            metric = query["MetricStat"]
            self.assertEqual("AWS/ApplicationELB", metric["Metric"]["Namespace"])
            self.assertEqual("RequestCount", metric["Metric"]["MetricName"])
            self.assertEqual("Sum", metric["Stat"])
            self.assertGreaterEqual(metric["Period"], 60)
            self.assertEqual(0, metric["Period"] % 60)

    def test_index_response_mentions_idle_note_only_when_enabled(self):
        with (
            patch.object(scaler, "_list_cluster_services", return_value={}),
            patch.object(scaler, "IDLE_SLEEP_MINUTES", 30),
        ):
            enabled = scaler._index_response()
        self.assertIn("go back to sleep", enabled["body"])

        with (
            patch.object(scaler, "_list_cluster_services", return_value={}),
            patch.object(scaler, "IDLE_SLEEP_MINUTES", 0),
        ):
            disabled = scaler._index_response()
        self.assertNotIn("go back to sleep", disabled["body"])


if __name__ == "__main__":
    unittest.main()
