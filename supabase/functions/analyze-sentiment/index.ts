const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS"
};
Deno.serve(async (req)=>{
  if (req.method === "OPTIONS") {
    return new Response("ok", {
      headers: corsHeaders
    });
  }
  if (req.method !== "POST") {
    return Response.json({
      error: "Method not allowed"
    }, {
      status: 405,
      headers: corsHeaders
    });
  }
  try {
    const { text } = await req.json();
    if (typeof text !== "string" || text.trim().length < 3 || text.length > 2000) {
      return Response.json({
        error: "Comment must contain 3–2000 characters"
      }, {
        status: 400,
        headers: corsHeaders
      });
    }
    const token = Deno.env.get("HF_TOKEN");
    const model = Deno.env.get("HF_MODEL_ID");
    if (!token || !model) {
      throw new Error("Inference configuration is missing");
    }
    const response = await fetch(`https://router.huggingface.co/hf-inference/models/${model}`, {
      method: "POST",
      headers: {
        Authorization: `Bearer ${token}`,
        "Content-Type": "application/json"
      },
      body: JSON.stringify({
        inputs: text.trim(),
        parameters: {
          top_k: 1
        }
      }),
      signal: AbortSignal.timeout(30000)
    });
    if (!response.ok) {
      console.error("Inference provider returned status:", response.status);
      return Response.json({
        error: "Sentiment analysis is temporarily unavailable"
      }, {
        status: 502,
        headers: corsHeaders
      });
    }
    const prediction = await response.json();
    // Text classification normally returns an array of
    // { label, score } objects when top_k is specified.
    const result = Array.isArray(prediction) ? prediction[0] : prediction;
    if (!result || typeof result.label !== "string" || typeof result.score !== "number") {
      throw new Error("Unexpected classification response");
    }
    return Response.json({
      sentiment: result.label,
      confidence: result.score
    }, {
      headers: corsHeaders
    });
  } catch (error) {
    console.error("Sentiment analysis failed:", error);
    return Response.json({
      error: "Unable to analyze comment"
    }, {
      status: 500,
      headers: corsHeaders
    });
  }
});
