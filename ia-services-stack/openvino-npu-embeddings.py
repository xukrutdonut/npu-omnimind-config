import os
import time
import asyncio
from typing import List, Union, Optional
from fastapi import FastAPI, HTTPException, Header
from pydantic import BaseModel
import uvicorn
from transformers import AutoTokenizer
from optimum.intel import OVModelForFeatureExtraction
import torch
import numpy as np

# ---------------------------------------------------------------------------
# Configuración
# ---------------------------------------------------------------------------
# Puedes cambiar el modelo por uno en español o multilingüe como:
# intfloat/multilingual-e5-small o sentence-transformers/paraphrase-multilingual-MiniLM-L12-v2
DEFAULT_MODEL_ID = os.getenv("EMBEDDING_MODEL", "sentence-transformers/all-MiniLM-L6-v2")
DEVICE = os.getenv("OPENVINO_DEVICE", "NPU")
PORT = int(os.getenv("PORT", "8283"))  # Puerto distinto al del chat (8282)

app = FastAPI(title="OpenVINO NPU Embeddings Server")

# Caché global
_model = None
_tokenizer = None

def load_model():
    global _model, _tokenizer
    if _model is None:
        print(f"[*] Cargando {DEFAULT_MODEL_ID} en {DEVICE}...")
        _tokenizer = AutoTokenizer.from_pretrained(DEFAULT_MODEL_ID)
        # Export=True descarga los pesos de PyTorch y los convierte a OpenVINO IR
        _model = OVModelForFeatureExtraction.from_pretrained(DEFAULT_MODEL_ID, export=True)
        _model.to(DEVICE)
        print("[*] ¡Modelo cargado correctamente en la NPU!")

# ---------------------------------------------------------------------------
# Pydantic Schemas
# ---------------------------------------------------------------------------
class EmbeddingRequest(BaseModel):
    input: Union[str, List[str]]
    model: Optional[str] = DEFAULT_MODEL_ID

# ---------------------------------------------------------------------------
# Endpoints
# ---------------------------------------------------------------------------
@app.on_event("startup")
async def startup_event():
    # Cargar el modelo en background al iniciar el servidor
    asyncio.create_task(asyncio.to_thread(load_model))

@app.post("/v1/embeddings")
async def create_embeddings(req: EmbeddingRequest):
    if _model is None:
        raise HTTPException(status_code=503, detail="Model is still loading. Please try again in a few seconds.")
    
    # Normalizar input a lista
    texts = req.input if isinstance(req.input, list) else [req.input]

    # Tokenizar
    inputs = _tokenizer(texts, padding=True, truncation=True, return_tensors="pt")
    
    # Inferir en la NPU (se corre en un thread para no bloquear el event loop)
    def do_infer():
        with torch.no_grad():
            outputs = _model(**inputs)
            # Pooling (mean pooling)
            attention_mask = inputs['attention_mask']
            token_embeddings = outputs.last_hidden_state
            
            input_mask_expanded = attention_mask.unsqueeze(-1).expand(token_embeddings.size()).float()
            sum_embeddings = torch.sum(token_embeddings * input_mask_expanded, 1)
            sum_mask = torch.clamp(input_mask_expanded.sum(1), min=1e-9)
            embeddings = sum_embeddings / sum_mask
            
            # Normalizar los embeddings (L2)
            embeddings = torch.nn.functional.normalize(embeddings, p=2, dim=1)
            return embeddings.cpu().numpy()

    embeddings_array = await asyncio.to_thread(do_infer)
    
    # Construir respuesta OpenAI Compatible
    data = []
    for i, emb in enumerate(embeddings_array):
        data.append({
            "object": "embedding",
            "index": i,
            "embedding": emb.tolist()
        })
        
    prompt_tokens = int(inputs['attention_mask'].sum())

    return {
        "object": "list",
        "data": data,
        "model": req.model,
        "usage": {
            "prompt_tokens": prompt_tokens,
            "total_tokens": prompt_tokens
        }
    }

if __name__ == "__main__":
    print(f"[*] Iniciando Servidor de Embeddings en puerto {PORT} usando la NPU...")
    uvicorn.run(app, host="0.0.0.0", port=PORT)
