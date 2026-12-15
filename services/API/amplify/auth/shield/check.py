"""Read-only production checks. CloudFormation owns the association."""
import time

import boto3
import cfnresponse


def check(settings):
    pool = settings["PoolArn"]
    cognito = boto3.client("cognito-idp")

    def describe(client_id):
        return cognito.describe_user_pool_client(
            UserPoolId=pool.split("/")[-1], ClientId=client_id
        )["UserPoolClient"]

    client = describe(settings["ClientId"])
    flows = set(client.get("ExplicitAuthFlows", []))
    enforced = settings.get("Enforced") == "true"
    gateway_id = settings.get("ProtectedClientId")
    if client.get("ClientSecret") or "ALLOW_REFRESH_TOKEN_AUTH" not in flows:
        raise ValueError("Expected a refreshable public client")
    if enforced:
        if not gateway_id or flows != {"ALLOW_REFRESH_TOKEN_AUTH"}:
            raise ValueError("Expected a protected client and refresh-only public client")
    elif "ALLOW_USER_AUTH" not in flows:
        raise ValueError("Expected the live public client with interactive sign-in enabled")
    if gateway_id:
        gateway = describe(gateway_id)
        if not gateway.get("ClientSecret") or "ALLOW_USER_AUTH" not in gateway.get("ExplicitAuthFlows", []):
            raise ValueError("Expected a confidential interactive sign-in client")

    topic = boto3.client("sns").get_topic_attributes(TopicArn=settings["TopicArn"])["Attributes"]
    if int(topic["SubscriptionsConfirmed"]) < 1:
        raise ValueError("Service alarm topic requires a confirmed subscription")
    key = settings["KeyArn"]
    if topic.get("KmsMasterKeyId") not in (key, key.split("/")[-1]):
        raise ValueError("Service alarm topic uses an unexpected encryption key")

    waf = boto3.client("wafv2")
    for _ in range(12):
        try:
            acl = waf.get_web_acl_for_resource(ResourceArn=pool).get("WebACL")
        except waf.exceptions.WAFNonexistentItemException:
            acl = None
        if acl and acl["ARN"] != settings["WebAclArn"]:
            raise ValueError("A different firewall is already associated with this pool")
        if settings["Phase"] == "Before" or acl:
            return
        time.sleep(5)
    raise ValueError("Could not verify the new firewall association")


def handler(event, context):
    status = cfnresponse.SUCCESS
    reason = "verified"
    try:
        if event["RequestType"] != "Delete":
            check(event["ResourceProperties"])
    except Exception as exc:
        status = cfnresponse.FAILED
        reason = str(exc) if type(exc) is ValueError else type(exc).__name__
    cfnresponse.send(
        event, context, status, {"Status": reason}, event["LogicalResourceId"], reason=reason
    )
