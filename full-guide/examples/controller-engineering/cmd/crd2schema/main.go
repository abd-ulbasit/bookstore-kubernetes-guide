// crd2schema prints the openAPIV3Schema of a CRD's first version as JSON
// Schema, the file a kubeconform -schema-location template points at. It needs
// no cluster. (kubeconform's own helper, openapi2jsonschema.py, needs Python.)
package main

import (
	"encoding/json"
	"fmt"
	"os"

	apiextv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	"sigs.k8s.io/yaml"
)

// closeObjects forbids fields the schema does not name, as the API server's
// pruning would drop them: a typo then fails kubeconform -strict.
func closeObjects(s *apiextv1.JSONSchemaProps) {
	if s.Type == "object" && len(s.Properties) > 0 && s.AdditionalProperties == nil {
		s.AdditionalProperties = &apiextv1.JSONSchemaPropsOrBool{Allows: false}
	}
	for k, p := range s.Properties {
		p := p
		closeObjects(&p)
		s.Properties[k] = p
	}
	if s.Items != nil && s.Items.Schema != nil {
		closeObjects(s.Items.Schema)
	}
}

func main() {
	b, err := os.ReadFile(os.Args[1])
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	var crd apiextv1.CustomResourceDefinition
	if err := yaml.Unmarshal(b, &crd); err != nil || len(crd.Spec.Versions) == 0 {
		fmt.Fprintln(os.Stderr, "not a CRD:", err)
		os.Exit(1)
	}
	root := crd.Spec.Versions[0].Schema.OpenAPIV3Schema
	for k, p := range root.Properties {
		p := p
		closeObjects(&p)
		root.Properties[k] = p
	}
	out, _ := json.MarshalIndent(root, "", "  ")
	fmt.Println(string(out))
}
