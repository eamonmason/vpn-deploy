"""
Helper functions for interacting with AWS.
"""

import logging
from collections import defaultdict
from datetime import UTC, datetime, timedelta
from ipaddress import ip_address

import boto3
from pydantic import BaseModel

APPLICATION_NAME_KEY = "application-name"
APPLICATION_NAME_VALUE = "wireguard-vpn"

# (protocol, port) ingress rules that stay open to the world when update_security_group
# clamps every other rule to the caller's /32.
# 51820: WireGuard handshake (cryptographically secured).
# 51413: BitTorrent tcp+udp, DNAT-forwarded over wg0 to the torrent peer (see the
# vpn-image repo's wg0.conf.template PostUp).
# 41443: AmneziaWG, for networks that block WireGuard (cryptographically secured).
WORLD_OPEN_PORTS = {("udp", 51820), ("tcp", 51413), ("udp", 51413), ("udp", 41443)}
SSH_PORT = ("tcp", 22)

if len(logging.getLogger().handlers) > 0:
    logging.getLogger().setLevel(logging.INFO)
else:
    logging.basicConfig(
        level=logging.DEBUG, format="%(asctime)s %(levelname)s:%(message)s"
    )
logger = logging.getLogger(__name__)


class SecurityGroupRule(BaseModel):
    IpProtocol: str
    FromPort: int
    ToPort: int
    IpRanges: list[dict]


class SecurityGroup(BaseModel):
    GroupId: str
    IpPermissions: list[SecurityGroupRule]


class AutoScalingGroup(BaseModel):
    AutoScalingGroupName: str
    DesiredCapacity: int


class Ec2Instance(BaseModel):
    InstanceId: str
    State: dict
    SecurityGroups: list[dict]
    NetworkInterfaces: list[dict]
    LaunchTime: datetime


def get_asg(aws_region: str) -> AutoScalingGroup:
    """
    Gets the ASG for the VPN.
    @param aws_region: The AWS region to use
    @return: The ASG object
    """
    client = boto3.client("autoscaling", region_name=aws_region)
    response = client.describe_auto_scaling_groups(
        Filters=[
            {"Name": f"tag:{APPLICATION_NAME_KEY}", "Values": [APPLICATION_NAME_VALUE]},
        ]
    )
    return AutoScalingGroup(**response["AutoScalingGroups"][0])


def update_asg_capacity(
    asg: AutoScalingGroup, region: str, desired_capacity: int
) -> int:
    """
    Toggles the ASG to have an instance on or off.
    @param asg: The ASG to toggle
    @return: The new capacity setting of the ASG (either 0 or 1)
    """
    client = boto3.client("autoscaling", region_name=region)
    current_capacity = asg.DesiredCapacity
    if desired_capacity != current_capacity:
        logger.debug(
            "Updating ASG capacity to %s in region %s", desired_capacity, region
        )
        client.update_auto_scaling_group(
            AutoScalingGroupName=asg.AutoScalingGroupName,
            DesiredCapacity=desired_capacity,
        )
    else:
        logger.debug(
            "ASG capacity is already %s in region %s", desired_capacity, region
        )
    return desired_capacity


def _get_instance_public_ip(asg: AutoScalingGroup, region) -> str:
    """Gets the public IP address of the instance."""
    instance_ec2 = get_instance_from_asg(asg, region)
    return instance_ec2.NetworkInterfaces[0]["Association"]["PublicIp"]


def get_instance_from_asg(asg: AutoScalingGroup, region: str) -> Ec2Instance:
    """Gets the EC2 instance details from the ASG."""
    asg_client = boto3.client("autoscaling", region_name=region)
    response = asg_client.describe_auto_scaling_instances()
    vm_instance_id = None
    for instance in response["AutoScalingInstances"]:
        # After a quick off/on the old instance is still listed while it terminates;
        # using it would point DNS at a server that is going away.
        if instance["LifecycleState"].startswith("Terminat"):
            continue
        if instance["AutoScalingGroupName"] == asg.AutoScalingGroupName:
            vm_instance_id = instance["InstanceId"]
            break
    if vm_instance_id is not None:
        client = boto3.client("ec2", region_name=region)
        response = client.describe_instances(InstanceIds=[vm_instance_id])
        return Ec2Instance(**response["Reservations"][0]["Instances"][0])
    else:
        raise ValueError(f"No instance found for {asg.AutoScalingGroupName}")


def _to_ip_permissions(rules: set[tuple]) -> list[dict]:
    """Groups (protocol, from_port, to_port, cidr) tuples into boto3 IpPermissions."""
    grouped = defaultdict(list)
    for protocol, from_port, to_port, cidr in rules:
        grouped[(protocol, from_port, to_port)].append(cidr)
    permissions = []
    for (protocol, from_port, to_port), cidrs in grouped.items():
        permission: dict = {"IpProtocol": protocol}
        if from_port is not None:
            permission |= {"FromPort": from_port, "ToPort": to_port}
        ipv4 = [{"CidrIp": c} for c in cidrs if ":" not in c]
        ipv6 = [{"CidrIpv6": c} for c in cidrs if ":" in c]
        if ipv4:
            permission["IpRanges"] = ipv4
        if ipv6:
            permission["Ipv6Ranges"] = ipv6
        permissions.append(permission)
    return permissions


def update_security_group(
    asg: AutoScalingGroup, allowed_client_ip: str, region_name: str
) -> None:
    """
    Opens WORLD_OPEN_PORTS to everyone and restricts every other rule to the caller's
    IPv4 or IPv6 address. Missing rules are recreated, so a damaged group is repaired
    the next time the VPN is started. New rules are added before old ones are removed,
    so a failed call can never leave the group without its WireGuard rule.
    """
    # Raises ValueError on a malformed address, before anything is changed
    client_ip = ip_address(allowed_client_ip)
    client_cidr = f"{client_ip}/{client_ip.max_prefixlen}"

    instance_ec2 = get_instance_from_asg(asg, region_name)
    ec2 = boto3.client("ec2", region_name=region_name)
    security_group_id = instance_ec2.SecurityGroups[0]["GroupId"]
    permissions = ec2.describe_security_groups(GroupIds=[security_group_id])[
        "SecurityGroups"
    ][0]["IpPermissions"]

    current = {
        (p["IpProtocol"], p.get("FromPort"), p.get("ToPort"), cidr)
        for p in permissions
        for cidr in [r["CidrIp"] for r in p.get("IpRanges", [])]
        + [r["CidrIpv6"] for r in p.get("Ipv6Ranges", [])]
    }

    def is_world_open(rule: tuple) -> bool:
        protocol, from_port, to_port, _ = rule
        return from_port == to_port and (protocol, from_port) in WORLD_OPEN_PORTS

    world_open = {(proto, port, port, "0.0.0.0/0") for proto, port in WORLD_OPEN_PORTS}
    restricted = {r for r in current if not is_world_open(r)}
    ssh_protocol, ssh_port = SSH_PORT
    clamped = {(*r[:3], client_cidr) for r in restricted}
    clamped.add((ssh_protocol, ssh_port, ssh_port, client_cidr))

    to_add = (world_open | clamped) - current
    to_remove = restricted - clamped
    if to_add:
        ec2.authorize_security_group_ingress(
            GroupId=security_group_id, IpPermissions=_to_ip_permissions(to_add)
        )
    if to_remove:
        ec2.revoke_security_group_ingress(
            GroupId=security_group_id, IpPermissions=_to_ip_permissions(to_remove)
        )
    if not to_add and not to_remove:
        logger.info("No security group changes needed")


def set_dns_alias(
    alias_name: str, hosted_zone_name: str, asg: AutoScalingGroup, region: str
) -> dict:
    """
    Sets the DNS alias to point to the given IP address.
    """
    action = "CREATE"
    public_ip = _get_instance_public_ip(asg, region)
    logger.debug("Setting DNS alias %s to %s", alias_name, public_ip)
    client = boto3.client("route53")
    hosted_zone_id = client.list_hosted_zones_by_name(DNSName=hosted_zone_name)[
        "HostedZones"
    ][0]["Id"]
    for r in client.list_resource_record_sets(HostedZoneId=hosted_zone_id)[
        "ResourceRecordSets"
    ]:
        if r["Name"] == alias_name + ".":
            action = "UPSERT"
            break

    return client.change_resource_record_sets(
        ChangeBatch={
            "Changes": [
                {
                    "Action": action,
                    "ResourceRecordSet": {
                        "Name": alias_name,
                        "ResourceRecords": [
                            {
                                "Value": public_ip,
                            },
                        ],
                        "TTL": 60,
                        "Type": "A",
                    },
                },
            ],
            "Comment": "VPN A record",
        },
        HostedZoneId=hosted_zone_id,
    )


def get_network_bytes_sum(
    instance_id: str, region: str, window_minutes: int, end_time: datetime | None = None
) -> int | None:
    """
    Sums NetworkIn + NetworkOut for an instance over the trailing window, using the free
    5-minute basic-monitoring datapoints (no detailed monitoring required).
    @param end_time: the reference "now" for the window; defaults to the real current time.
    Callers evaluating uptime and idle-traffic together should pass the same "now" they used
    for the uptime calculation, so both checks are measured against a single consistent clock.
    @return: total bytes transferred, or None if no datapoints are available yet
    (e.g. a just-launched instance) - callers should treat that as "unknown", not "idle".
    """
    client = boto3.client("cloudwatch", region_name=region)
    end_time = end_time or datetime.now(UTC)
    start_time = end_time - timedelta(minutes=window_minutes)
    response = client.get_metric_data(
        MetricDataQueries=[
            {
                "Id": f"{metric.lower()}_sum",
                "MetricStat": {
                    "Metric": {
                        "Namespace": "AWS/EC2",
                        "MetricName": metric,
                        "Dimensions": [{"Name": "InstanceId", "Value": instance_id}],
                    },
                    "Period": 300,
                    "Stat": "Sum",
                },
            }
            for metric in ("NetworkIn", "NetworkOut")
        ],
        StartTime=start_time,
        EndTime=end_time,
    )
    values = [v for result in response["MetricDataResults"] for v in result["Values"]]
    if not values:
        return None
    return int(sum(values))


def publish_notification(topic_arn: str, subject: str, message: str) -> None:
    """
    Publishes a notification message (e.g. an auto-stop alert) to an SNS topic.
    """
    client = boto3.client("sns")
    client.publish(TopicArn=topic_arn, Subject=subject, Message=message)
