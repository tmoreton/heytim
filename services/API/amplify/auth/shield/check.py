"""Read-only production checks. CloudFormation owns the association."""
import time

import boto3
import cfnresponse


def check(settings):
    pool = settings["PoolArn"]
    client = boto3.client("cognito-idp").describe_user_pool_client(
        UserPoolId=pool.split("/")[-1], ClientId=settings["ClientId"]
    )["UserPoolClient"]
    if client.get("ClientSecret") or "ALLOW_USER_AUTH" not in client.get("ExplicitAuthFlows", []):
        raise ValueError("Expected the live public client with interactive sign-in enabled")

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
