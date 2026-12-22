"""Ask pipeline: POST /ask/run {"question": "..."} answers from the documents stored in Qdrant.

Flow: embed question (Ollama) -> top 3 matches (Qdrant) -> prompt with those matches -> answer (Ollama).
"""

import os

from haystack import Pipeline
from haystack.components.builders import ChatPromptBuilder
from haystack.dataclasses import ChatMessage
from haystack_integrations.components.embedders.ollama import OllamaTextEmbedder
from haystack_integrations.components.generators.ollama import OllamaChatGenerator
from haystack_integrations.components.retrievers.qdrant import QdrantEmbeddingRetriever
from haystack_integrations.document_stores.qdrant import QdrantDocumentStore

from hayhooks.server.utils.base_pipeline_wrapper import BasePipelineWrapper

PROMPT = [
    ChatMessage.from_system(
        "Answer only from the numbered documents. Cite the numbers you used, like [1]. "
        "If the documents do not contain the answer, say so."
    ),
    ChatMessage.from_user(
        "{% for doc in documents %}[{{ loop.index }}] {{ doc.content }}\n{% endfor %}\nQuestion: {{ question }}"
    ),
]


class PipelineWrapper(BasePipelineWrapper):
    def setup(self) -> None:
        ollama = os.environ["OLLAMA_URL"]
        store = QdrantDocumentStore(
            url=os.environ["QDRANT_URL"],
            index=os.environ.get("QDRANT_INDEX", "lab"),
            embedding_dim=int(os.environ.get("EMBEDDING_DIM", "768")),
        )
        p = Pipeline()
        p.add_component("embedder", OllamaTextEmbedder(model=os.environ["EMBED_MODEL"], url=ollama))
        p.add_component("retriever", QdrantEmbeddingRetriever(document_store=store, top_k=3))
        p.add_component("prompt", ChatPromptBuilder(template=PROMPT, required_variables=["question", "documents"]))
        p.add_component("llm", OllamaChatGenerator(model=os.environ["CHAT_MODEL"], url=ollama, timeout=300))
        p.connect("embedder.embedding", "retriever.query_embedding")
        p.connect("retriever.documents", "prompt.documents")
        p.connect("prompt.prompt", "llm.messages")
        self.pipeline = p

    def run_api(self, question: str) -> dict:
        """Answer the question. Returns the answer plus the documents it was built from."""
        result = self.pipeline.run(
            {"embedder": {"text": question}, "prompt": {"question": question}},
            include_outputs_from={"retriever"},
        )
        return {
            "answer": result["llm"]["replies"][0].text,
            "sources": [d.content for d in result["retriever"]["documents"]],
        }
