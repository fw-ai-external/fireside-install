output "vpc_id" {
  value = aws_vpc.this.id
}

output "subnet_id" {
  description = "The runtime's private subnet."
  value       = aws_subnet.private.id

  # Nothing using it starts before the DNS Firewall filters the VPC: on a
  # fresh install the runtime instance, and so any job, waits for it.
  depends_on = [aws_route53_resolver_firewall_rule_group_association.this]
}

output "security_group_id" {
  description = "The runtime's security group: no ingress, HTTPS egress only (through the firewall)."
  value       = aws_security_group.runtime.id
}

output "availability_zone" {
  value = var.availability_zone
}

output "tls_inspection_ca_pem" {
  description = "The CA the firewall signs inspected connections with. Pass it to runtime-vm's extra_ca_pem, so the runtime's gate trusts the firewall."
  value       = local.inspection_ca_pem
}

output "firewall_arn" {
  value = aws_networkfirewall_firewall.this.arn
}

output "allowed_hosts" {
  description = "The hosts the firewall lets through: the Fireworks API's (call by call), plus Hugging Face's with allow_hugging_face."
  value       = concat(local.api_allowlist.hosts, var.allow_hugging_face ? local.hugging_face_hosts : [])
}

output "dns_allowed_domains" {
  description = "The names the VPC resolves with dns_firewall (Route 53 Resolver DNS Firewall domains); every other name gets NXDOMAIN. Empty without dns_firewall."
  value       = var.dns_firewall ? local.dns_allowed_domains : []
}
