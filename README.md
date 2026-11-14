# BYOVA gateway for Amazon Lex

This repository builds the Webex Contact Center BYOVA gateway in an AWS account and connects it to Amazon Lex. You run one command from AWS CloudShell. The command creates the load balancer, the Fargate task, the gateway image, DNS, logging, and a watcher that restarts the task when a Lex bot is added or removed.

The domain, the public hosted zone, and an issued certificate must already exist. The script does not register a domain and it does not create the certificate.

## What you get

- One internet-facing load balancer on port 443.
- One Fargate task (1 vCPU, 2 GB) running the [Webex BYOVA gateway](https://github.com/webex/webex-byova-gateway-python).
- Lex audio sent to Webex as raw G.711 mu-law chunks. The published gateway sends one WAV file, which Webex does not play, so the image build applies that fix.
- A private S3 object that holds the gateway settings for your hostname.
- Text conversation logs for every Lex bot alias, with English left enabled on the alias.
- A check every minute. When a bot appears or disappears, Fargate starts again so Control Hub can list the new bot. The task is left alone when the bot list has not changed.
- An IAM group for lab users. Members can create Lex bots and read the gateway and Lex logs. They cannot change the load balancer or the task.

The gateway lists every Lex bot in the same account and region. Everyone using this gateway sees the same list.

## Cost

Left running all day, this size is roughly two US dollars a day in `us-east-1`: the Fargate task, the load balancer, and the public IPv4 addresses. Lex speech is billed only while calls are happening. Delete the stack when the lab is finished.

## Before you run the script

1. Register a domain, or use one you already own.
2. In Route 53, create a **public** hosted zone for that domain. Copy the Hosted zone ID. It looks like `Z0123456789ABC`.
3. If the registrar is not Route 53, set the domain's name servers to the four name servers shown on the hosted zone.
4. In AWS Certificate Manager, in the **same region** where you will run the gateway, request a public certificate for the gateway hostname, for example `byova.example.com`. Validate it with DNS. Wait until the status is **Issued**. Copy the certificate ARN.
5. Do not create an A record for the hostname. The script creates the alias to the load balancer.
6. The region must have a default VPC with subnets in at least two Availability Zones. A new AWS account has this.

## Deploy from CloudShell

Open CloudShell in the same region as the certificate. The shell is already logged into the account.

```bash
git clone https://github.com/mdanylch/BYOVA_AWS_Lex_cloudformation.git
cd BYOVA_AWS_Lex_cloudformation
chmod +x deploy.sh delete.sh
./deploy.sh \
  --hostname byova.example.com \
  --certificate-arn arn:aws:acm:us-east-1:123456789012:certificate/your-certificate-id \
  --hosted-zone-id Z0123456789ABC
```

Use your hostname, certificate ARN, and hosted zone ID. The first run usually takes 10 to 15 minutes. CodeBuild builds the image, then Fargate downloads it and the load balancer health check turns green.

When it finishes, the script prints the WebSocket URL and the Service App domain. Run the same command again later to rebuild the image and update the stack.

Add each lab user to the IAM group printed at the end, named `byova-gateway-lab-users` unless you changed the stack name. In the IAM console, open the group and add the users. Those users can open the Lex console and CloudWatch logs.

## Register the gateway in Webex

Use the hostname and WebSocket URL from the script output.

1. In Webex Control Hub, create a Service App for the BYOVA gateway. The Data Exchange domain is the hostname only, such as `byova.example.com`. Do not include `wss://` or a path. Choose the schema **VoiceVirtualAgent_WebSocket**.
2. Authorize the Service App and create an access token.
3. On the developer portal, register a data source. In the header, set `Authorization` to `Bearer` followed by the Service App token. The token already filled in on that page is a personal token and is rejected. The body is:

```json
{
  "schemaId": "a38a10b7-43e4-4676-a076-a7d6dce9387d",
  "url": "wss://byova.example.com",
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

Gateway logs are in CloudWatch under `/ecs/byova-gateway`. Lex conversation logs are under `/aws/lex/byova-gateway`.

## Remove the lab

This deletes the load balancer, the task, the image, the DNS record, and the log groups. It does not delete Lex bots.

```bash
./delete.sh --region us-east-1
```

Use the region where you deployed.

## Files

| File | Purpose |
| --- | --- |
| `deploy.sh` | Command you run in CloudShell |
| `template.yaml` | CloudFormation template for the account |
| `config/gateway.yaml.tpl` | Gateway settings, with the hostname filled in at deploy time |
| `lambda/lambda_function.py` | Turns on Lex logs and restarts Fargate when the bot list changes |
| `delete.sh` | Removes the stack |
