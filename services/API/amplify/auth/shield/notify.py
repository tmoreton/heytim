"""Only forward a fixed summary. Never forward request bodies or alarm history."""
import os

import boto3


def handler(event, context):
    data = event["alarmData"]
    if data["state"]["value"] != "ALARM":
        return
    # CloudWatch grants invocation only to the two alarms in this stack.
    name = data["alarmName"]
    if "SignInFailureAlarm" in name:
        summary = "At least 10 sign-in requests failed in a minute."
    elif "SignInBlockedAlarm" in name:
        summary = "AWS WAF blocked repeated sign-in requests."
    else:
        raise ValueError("Unexpected sign-in alarm")
    boto3.client("sns").publish(
        TopicArn=os.environ["ALARM_TOPIC_ARN"],
        Subject="HeyTim sign-in alert",
        Message=f"{summary}\n\nReview the Cognito authentication metrics and AWS WAF blocks in CloudWatch.\n\n{name}",
    )
