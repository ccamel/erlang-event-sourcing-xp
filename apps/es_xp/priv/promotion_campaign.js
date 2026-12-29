function main(input) {
  switch (input.op) {
    case "init":
      return {state: {status: "new", budget_remaining: 0, claims: []}};
    case "decide":
      return decide(input.command, input.state);
    case "apply":
      return {state: apply(input.event, input.state)};
    default:
      throw new Error(`unknown operation: ${input.op}`);
  }
}

function decide(command, state) {
  if (command.schema_version !== 1) {
    return {rejected: "invalid_command"};
  }

  const payload = command.payload;

  if (command.type === "open_campaign" && state.status === "new" &&
      Number.isInteger(payload.budget) && payload.budget > 0) {
    return {accepted: [{
      type: "campaign_opened",
      schema_version: 1,
      payload: {budget: payload.budget}
    }]};
  }

  if (command.type === "claim_discount" && state.status === "open" &&
      typeof payload.customer_id === "string" &&
      Number.isInteger(payload.cart_total) && payload.cart_total > 0 &&
      ["gold", "standard"].includes(payload.tier)) {
    if (state.claims.some(claim => claim.customer_id === payload.customer_id)) {
      return {rejected: "already_claimed"};
    }

    const rate = payload.tier === "gold" ? 0.20 : 0.10;
    const amount = Math.floor(payload.cart_total * rate);
    if (amount > state.budget_remaining) {
      return {rejected: "budget_exhausted"};
    }

    return {accepted: [{
      type: "discount_granted",
      schema_version: 1,
      payload: {customer_id: payload.customer_id, amount}
    }]};
  }

  if (command.type === "close_campaign" && state.status === "open") {
    return {accepted: [{type: "campaign_closed", schema_version: 1, payload: {}}]};
  }

  return {rejected: "invalid_command"};
}

function apply(event, state) {
  if (event.schema_version !== 1) {
    throw new Error(`unsupported ${event.type} version: ${event.schema_version}`);
  }

  const payload = event.payload;
  switch (event.type) {
    case "campaign_opened":
      return {...state, status: "open", budget_remaining: payload.budget};
    case "discount_granted":
      return {
        ...state,
        budget_remaining: state.budget_remaining - payload.amount,
        claims: [...state.claims, {
          customer_id: payload.customer_id,
          amount: payload.amount
        }]
      };
    case "campaign_closed":
      return {...state, status: "closed"};
    default:
      throw new Error(`unknown event: ${event.type}`);
  }
}
