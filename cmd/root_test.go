package cmd

import "testing"

func TestSyncOutputIndicatesError(t *testing.T) {
	const outdatedMessage = "Configuration is outdated, please update it with command cic update_config"

	tests := []struct {
		name   string
		output string
		want   bool
	}{
		{
			name:   "empty output",
			output: "",
			want:   false,
		},
		{
			name:   "whitespace only",
			output: " \n\t\n",
			want:   false,
		},
		{
			name:   "outdated config message",
			output: outdatedMessage + "\n",
			want:   false,
		},
		{
			name:   "rpc failure output",
			output: "RPC response failure: {\"error\": \"No block at height 0\", \"success\": false}\n",
			want:   true,
		},
		{
			name:   "generic exception output",
			output: "The singleton has not been launched yet\n",
			want:   true,
		},
		{
			name:   "outdated config message followed by error",
			output: outdatedMessage + "\nThe singleton has not been launched yet\n",
			want:   true,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := syncOutputIndicatesError([]byte(tt.output))
			if got != tt.want {
				t.Fatalf("syncOutputIndicatesError(%q) = %v, want %v", tt.output, got, tt.want)
			}
		})
	}
}
