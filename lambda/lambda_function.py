"""Enable Lex conversation logs, and restart the gateway when a new bot appears.

The gateway caches its Lex bot list once, the first time Control Hub asks for it.
A new bot stays hidden until the Fargate task starts again. This function remembers
the bots it has already seen and restarts the service only when that set changes.
"""

import json
import logging
import os
import re

import boto3
from botocore.exceptions import ClientError

LOG_GROUP_ARN = os.environ["LOG_GROUP_ARN"]
CLUSTER_NAME = os.environ["CLUSTER_NAME"]
SERVICE_NAME = os.environ["SERVICE_NAME"]
BOT_STATE_PARAMETER = os.environ["BOT_STATE_PARAMETER"]

BOT_ID = re.compile(r"^[0-9A-Za-z]{10}$")
logger = logging.getLogger()
logger.setLevel(logging.INFO)

lex = boto3.client("lexv2-models")
ssm = boto3.client("ssm")
ecs = boto3.client("ecs")


def prefix_for(name: str) -> str:
    cleaned = re.sub(r"[^A-Za-z0-9_./-]", "_", name).strip("_/")
    return (cleaned or "bot")[:128]


def already_enabled(settings: dict | None) -> bool:
    if not settings:
        return False
    for item in settings.get("textLogSettings") or []:
        if not item.get("enabled"):
            continue
        destination = (item.get("destination") or {}).get("cloudWatch") or {}
        if destination.get("cloudWatchLogGroupArn") == LOG_GROUP_ARN:
            return True
    return False


def desired_settings(bot_name: str) -> dict:
    return {
        "textLogSettings": [
            {
                "enabled": True,
                "destination": {
                    "cloudWatch": {
                        "cloudWatchLogGroupArn": LOG_GROUP_ARN,
                        "logPrefix": prefix_for(bot_name),
                    }
                },
            }
        ]
    }


def pages(method, result_key: str, **kwargs):
    token = None
    while True:
        if token:
            kwargs["nextToken"] = token
        page = method(**kwargs)
        yield from page.get(result_key, [])
        token = page.get("nextToken")
        if not token:
            return


def enable_logs() -> list[str]:
    updated = []
    for bot in pages(lex.list_bots, "botSummaries"):
        bot_id = bot["botId"]
        bot_name = bot.get("botName", bot_id)
        for summary in pages(lex.list_bot_aliases, "botAliasSummaries", botId=bot_id):
            detail = lex.describe_bot_alias(
                botId=bot_id, botAliasId=summary["botAliasId"]
            )
            if detail.get("botAliasStatus") != "Available":
                continue
            locales_on = any(
                (spec or {}).get("enabled")
                for spec in (detail.get("botAliasLocaleSettings") or {}).values()
            )
            if already_enabled(detail.get("conversationLogSettings")) and locales_on:
                continue
            request = {
                "botId": bot_id,
                "botAliasId": detail["botAliasId"],
                "botAliasName": detail["botAliasName"],
                "botVersion": detail["botVersion"],
                "conversationLogSettings": desired_settings(bot_name),
            }
            locales = dict(detail.get("botAliasLocaleSettings") or {})
            if not locales:
                for locale in pages(
                    lex.list_bot_locales,
                    "botLocaleSummaries",
                    botId=bot_id,
                    botVersion=detail["botVersion"],
                ):
                    locales[locale["localeId"]] = {"enabled": True}
            for locale_id, spec in list(locales.items()):
                kept = dict(spec or {})
                kept["enabled"] = True
                locales[locale_id] = kept
            if locales:
                request["botAliasLocaleSettings"] = locales
            lex.update_bot_alias(**request)
            updated.append(f"{bot_name}/{detail['botAliasName']}")
    return updated


def discover_bots() -> dict[str, str]:
    """Return bot id to name for every bot that has an alias."""
    found = {}
    for bot in pages(lex.list_bots, "botSummaries"):
        bot_id = bot.get("botId")
        if not isinstance(bot_id, str) or not BOT_ID.fullmatch(bot_id):
            continue
        has_alias = False
        for _alias in pages(lex.list_bot_aliases, "botAliasSummaries", botId=bot_id):
            has_alias = True
            break
        if has_alias:
            found[bot_id] = str(bot.get("botName") or bot_id)[:128]
    return found


def load_known() -> set[str] | None:
    try:
        raw = ssm.get_parameter(Name=BOT_STATE_PARAMETER)["Parameter"]["Value"]
    except ssm.exceptions.ParameterNotFound:
        return None
    try:
        parsed = json.loads(raw)
    except json.JSONDecodeError:
        logger.warning("Stored bot list was unreadable; recording the current list")
        return None
    if not isinstance(parsed, list):
        return None
    if not all(isinstance(item, str) and BOT_ID.fullmatch(item) for item in parsed):
        return None
    return set(parsed)


def save_known(bot_ids: set[str]) -> None:
    ssm.put_parameter(
        Name=BOT_STATE_PARAMETER,
        Value=json.dumps(sorted(bot_ids)),
        Type="String",
        Overwrite=True,
    )


def service_ready() -> bool:
    try:
        described = ecs.describe_services(cluster=CLUSTER_NAME, services=[SERVICE_NAME])
    except ClientError as error:
        logger.info("Gateway service is not ready: %s", error.response["Error"]["Code"])
        return False
    if described.get("failures"):
        return False
    services = described.get("services") or []
    if not services or services[0].get("status") != "ACTIVE":
        return False
    return int(services[0].get("desiredCount") or 0) >= 1


def rollout_in_progress() -> bool:
    described = ecs.describe_services(cluster=CLUSTER_NAME, services=[SERVICE_NAME])
    services = described.get("services") or []
    return any(
        deployment.get("rolloutState") == "IN_PROGRESS"
        for deployment in services[0].get("deployments") or []
    )


def restart_for_new_bots(current: dict[str, str]) -> dict:
    known = load_known()
    current_ids = set(current)
    ready = service_ready()
    if known is None:
        save_known(current_ids)
        logger.info("Recorded %d existing Lex bots without restarting", len(current_ids))
        return {"restarted": False, "reason": "baseline", "bots": len(current_ids)}
    if current_ids == known:
        return {"restarted": False, "reason": "unchanged", "bots": len(current_ids)}
    added = sorted(current_ids - known)
    removed = sorted(known - current_ids)
    added_names = [current[bot_id] for bot_id in added]
    if not ready:
        logger.info("Bot list changed and the gateway service is not ready yet")
        return {
            "restarted": False,
            "reason": "service_not_ready",
            "added": added_names,
            "removed": removed,
        }
    if rollout_in_progress():
        logger.info("Bot list changed but a gateway rollout is already in progress")
        return {
            "restarted": False,
            "reason": "rollout_in_progress",
            "added": added_names,
            "removed": removed,
        }
    ecs.update_service(
        cluster=CLUSTER_NAME,
        service=SERVICE_NAME,
        forceNewDeployment=True,
    )
    save_known(current_ids)
    logger.info("Restarted gateway for new Lex bots: %s", added_names)
    return {"restarted": True, "added": added_names, "removed": removed}


def handler(event, context):
    del event, context
    updated = enable_logs()
    restart = restart_for_new_bots(discover_bots())
    return {"updated": updated, "restart": restart}
