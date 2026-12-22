"""Index pipeline: POST /index/run {"texts": [...]} embeds each text with Ollama and writes it to Qdrant.

Hayhooks loads every folder under HAYHOOKS_PIPELINES_DIR and exposes run_api as an HTTP endpoint.
Service addresses come from env vars set by the Helm chart.
"""

import os

from haystack import Document, Pipeline
from haystack.components.writers import DocumentWriter
from haystack.document_stores.types import DuplicatePolicy
from haystack_integrations.components.embedders.ollama import OllamaDocumentEmbedder
from haystack_integrations.document_stores.qdrant import QdrantDocumentStore

from hayhooks.server.utils.base_pipeline_wrapper import BasePipelineWrapper


class PipelineWrapper(BasePipelineWrapper):
    def setup(self) -> None:
        store = QdrantDocumentStore(
            url=os.environ["QDRANT_URL"],
            index=os.environ.get("QDRANT_INDEX", "lab"),
            embedding_dim=int(os.environ.get("EMBEDDING_DIM", "768")),
        )
        self.pipeline = Pipeline()
        self.pipeline.add_component(
            "embedder",
            OllamaDocumentEmbedder(model=os.environ["EMBED_MODEL"], url=os.environ["OLLAMA_URL"]),
        )
        # OVERWRITE keeps re-seeding idempotent: same text, same document id, one copy.
        self.pipeline.add_component("writer", DocumentWriter(document_store=store, policy=DuplicatePolicy.OVERWRITE))
        self.pipeline.connect("embedder.documents", "writer.documents")

    def run_api(self, texts: list[str]) -> int:
        """Store the given texts. Returns how many documents were written."""
        result = self.pipeline.run({"embedder": {"documents": [Document(content=t) for t in texts]}})
        return result["writer"]["documents_written"]
