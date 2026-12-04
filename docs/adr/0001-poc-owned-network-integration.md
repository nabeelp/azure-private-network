# POCs own their integration with the shared hub

The shared hub outlives individual POCs. Each POC owns both directions of its network peering, its private endpoints, and its links to shared private DNS zones; the shared networking project owns the hub, VPN, resolver, and reusable service DNS zones. Environment-specific Container Apps DNS zones and records belong to the POC rather than the shared networking project.

This boundary lets POCs connect and disconnect without redeploying the hub, at the cost of narrowly scoped permissions on shared resources and an explicit cleanup step for integration objects outside the POC resource group. Deleting a POC resource group alone is not the complete disconnection workflow. Cleanup must never delete shared resources or another POC's integration objects.
