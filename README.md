# BYOVA gateway for Amazon Lex

This repository builds the Webex Contact Center BYOVA gateway in an AWS account and connects it to Amazon Lex. You run one command from AWS CloudShell for each hostname. Each hostname gets its own load balancer, its own Fargate task, the gateway image, logging, and a watcher that restarts that task when a Lex bot is added or removed.

Create the DNS record and the certificate yourself before you rely on the hostname. The script does not create, change, or delete DNS. It also does not create the certificate.

## What you get

- One internet-facing load balancer on port 443 for that hostname.
- One Fargate task (1 vCPU, 2 GB) running the [Webex BYOVA gateway](https://github.com/webex/webex-byova-gateway-python). Run the command again with another hostname to add another station.
- Lex audio sent to Webex as raw G.711 mu-law chunks. The published gateway sends one WAV file, which Webex does not play, so the image build applies that fix.
- A private S3 object that holds the gateway settings for your hostname.
- Text conversation logs for every Lex bot alias, with English left enabled on the alias.
- A check every minute. When a bot appears or disappears, Fargate starts again so Control Hub can list the new bot. The task is left alone when the bot list has not changed.
- An IAM group for lab users. Members can create Lex bots and read the gateway and Lex logs. They cannot change the load balancer or the task.

The gateway lists every Lex bot in the same account and region. Everyone using this gateway sees the same list.

## Cost

Left running all day, one station is roughly two US dollars a day in `us-east-1`: the Fargate task, the load balancer, and the public IPv4 addresses. Each extra hostname adds another station at the same rate. Lex speech is billed only while calls are happening. Delete a station when that hostname is finished.

## Before you run the script

1. Register a domain, or use one you already own.
2. In Route 53, create a **public** hosted zone for that domain. Copy the Hosted zone ID. It looks like `Z0123456789ABC`.
3. If the registrar is not Route 53, set the domain's name servers to the four name servers shown on the hosted zone.
4. In AWS Certificate Manager, in the **same region** where you will run the gateway, request a public certificate that covers every hostname you will deploy, for example `byova-gateway.cisco-sre.com` and `byova-gateway2.cisco-sre.com`. A wildcard such as `*.cisco-sre.com` covers both. One certificate can list all of them. Validate it with DNS. Wait until the status is **Issued**. Copy the certificate ARN.
5. The region must have a default VPC with subnets in at least two Availability Zones. A new AWS account has this.
6. After the script finishes, create an alias A record for the hostname. Point it at the load balancer DNS name the script prints, and use the load balancer hosted zone id it prints. The script does not create this record.

## Deploy from CloudShell

Open CloudShell in the same region as the certificate. The shell is already logged into the account.

```bash
git clone https://github.com/mdanylch/BYOVA_AWS_Lex_cloudformation.git
cd BYOVA_AWS_Lex_cloudformation
chmod +x deploy.sh delete.sh
./deploy.sh \
  --hostname byova-gateway.cisco-sre.com \
  --certificate-arn arn:aws:acm:us-east-1:123456789012:certificate/your-certificate-id
```

Use your hostname and certificate ARN. The stack name is the first label of the hostname, so `byova-gateway.cisco-sre.com` creates stack `byova-gateway`. Repeat the command with `byova-gateway2.cisco-sre.com` to create the second station. Each hostname gets its own load balancer and its own Fargate task. The certificate must cover that hostname too. The first run for each hostname usually takes 10 to 15 minutes. CodeBuild builds the image, then Fargate downloads it and the load balancer health check turns green. Then create the DNS alias yourself, using the load balancer name printed at the end.

When it finishes, the script prints the WebSocket URL and the Service App domain. Run the same command again later, with the same hostname, to rebuild the image and update that station.

Add each lab user to the IAM group printed at the end. The group name is the stack name plus `-lab-users`, for example `byova-gateway2-lab-users`. In the IAM console, open the group and add the users. Those users can open the Lex console and CloudWatch logs.

## Register the gateway in Webex

Use the hostname and WebSocket URL from the script output.

1. In Webex Control Hub, create a Service App for the BYOVA gateway. The Data Exchange domain is the hostname only, such as `byova-gateway.cisco-sre.com`. Do not include `wss://` or a path. Choose the schema **VoiceVirtualAgent_WebSocket**.
2. Authorize the Service App and create an access token.
3. On the developer portal, register a data source. In the header, set `Authorization` to `Bearer` followed by the Service App token. The token already filled in on that page is a personal token and is rejected. The body is:

```json
{
  "schemaId": "a38a10b7-43e4-4676-a076-a7d6dce9387d",
  "url": "wss://byova-gateway.cisco-sre.com",
  "audience": "BYOVAGateway",
  "subject": "callAudioData",
  "nonce": "byova-lab-1",
  "tokenLifetimeMinutes": 1440
}
```

Replace the URL with the WebSocket URL from the script. It must match exactly, with `wss://` and with no path. Save the data source `id` from the response.

4. In Control Hub, go to Contact Center, Integrations, Features, and create a feature. The connector type is Service App. Choose the Service App you authorized. The Resource Identifier is the data source `id`, not the schema id.
5. In the flow, add a Virtual Agent activity. Select that feature, then select the Lex bot. The name shown is `aws_lex_websocket_connector: BotName`. Point the entry point at that flow and call the entry-point number.

## Lex bots

Create the bot in the same region as the gateway. Build the language, and set a voice on the language, or the caller hears silence. The test alias is enough. You do not create a separate alias.

On connect, the gateway sends the text `hello` so the bot can speak first. If no intent handles `hello`, that opening is silent and the caller has to speak first. Add an intent named Welcome with the utterances `hello`, `hi`, and `hey`. Give it an initial response such as "Hello. How can I help you?" and set the next step to wait for the caller to specify an intent. Then build the language again.

A new bot can take about two minutes to show up in Control Hub. Close the virtual agent list and open it again. A call that is already connected ends if a bot is created during that call, because the task is replaced.

Gateway logs are in CloudWatch under `/ecs/` plus the stack name. Lex conversation logs are under `/aws/lex/` plus the stack name. For `byova-gateway2.cisco-sre.com` those groups are `/ecs/byova-gateway2` and `/aws/lex/byova-gateway2`.

## Remove one station

Pass the hostname. This deletes that station's load balancer, Fargate task, image, and log groups. It does not delete the DNS record, the certificate, or Lex bots. Other hostnames in the same account are left running.

```bash
./delete.sh \
  --hostname byova-gateway.cisco-sre.com \
  --region us-east-1

./delete.sh \
  --hostname byova-gateway2.cisco-sre.com \
  --region us-east-1
```

Use the region where you deployed that hostname. The DNS alias stays. Change or remove that record yourself if the hostname should stop pointing at a deleted load balancer.

## Files

| File | Purpose |
| --- | --- |
| `deploy.sh` | Command you run in CloudShell |
| `template.yaml` | CloudFormation template for the account |
| `config/gateway.yaml.tpl` | Gateway settings, with the hostname filled in at deploy time |
| `lambda/lambda_function.py` | Turns on Lex logs and restarts Fargate when the bot list changes |
| `delete.sh` | Removes the stack |
